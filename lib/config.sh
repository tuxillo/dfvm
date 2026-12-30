#!/usr/bin/env bash
# dfvm — configuration & cache layout.
#
# Sourced by bin/dfvm. Defines:
#   - global defaults (overridable via environment)
#   - the shared per-user cache layout (XDG)
#   - project config discovery + parsing (.dfvm.toml)
#
# This file defines the INTERFACE. The lifecycle/build implementations in
# build-base.sh and lifecycle.sh consume the variables set here.

# ---------------------------------------------------------------------------
# Global defaults (environment-overridable)
# ---------------------------------------------------------------------------

# Back-compat: the tool was renamed dfly-vm -> dfvm. Honor a legacy DFLY_*
# override when its DFVM_* replacement is unset, so shells that still export the
# old names keep working.
for _v in VERSION MEMORY CPUS DISK_SIZE SWAP_SIZE DATA_DIR DOWNLOAD_URL SNAPSHOT_BASE_URL; do
    _new="DFVM_${_v}"; _old="DFLY_${_v}"
    [ -z "${!_new:-}" ] && [ -n "${!_old:-}" ] && printf -v "$_new" '%s' "${!_old}"
done
unset _v _new _old

# DragonFlyBSD release. New images at https://mirror-master.dragonflybsd.org/iso-images/
DFVM_VERSION="${DFVM_VERSION:-6.4.2}"

# Resource defaults (a project's .dfvm.toml overrides these per-VM).
DFVM_MEMORY="${DFVM_MEMORY:-8G}"
DFVM_CPUS="${DFVM_CPUS:-4}"
DFVM_DISK_SIZE="${DFVM_DISK_SIZE:-40G}"   # base image disk size (build-base only)
DFVM_SWAP_SIZE="${DFVM_SWAP_SIZE:-4G}"
# How long a guest may take to answer over SSH after boot, and to power off before
# its QEMU is killed (seconds).
DFVM_BOOT_TIMEOUT="${DFVM_BOOT_TIMEOUT:-120}"
DFVM_STOP_TIMEOUT="${DFVM_STOP_TIMEOUT:-120}"
# How long each of build-base's two install phases may take (seconds; 0: no limit).
DFVM_INSTALL_TIMEOUT="${DFVM_INSTALL_TIMEOUT:-3600}"
for _v in DFVM_BOOT_TIMEOUT DFVM_STOP_TIMEOUT DFVM_INSTALL_TIMEOUT; do
    if ! [[ "${!_v}" =~ ^[0-9]+$ ]]; then
        echo "error: ${_v} must be a number of seconds, not '${!_v}'" >&2
        exit 1
    fi
done
unset _v

# Installer download (bzip2-compressed ISO). Leave unset to derive per-version
# via dfvm_download_url(); set explicitly to override the mirror/URL entirely.
DFVM_DOWNLOAD_URL="${DFVM_DOWNLOAD_URL:-}"

# Snapshot channel: directory of the latest DEV builds, and of builds from the
# release branches (release candidates among them). Unlike a release, a snapshot
# filename embeds a build date + git revision, so the exact ISO is discovered by
# listing this directory (dfvm_snapshot_latest_filename) rather than derived from a
# version. `build-base --snapshot` consumes this to build a rolling base under the
# "snapshot" alias (dfly-snapshot-base.qcow2); `build-base --version V` does when the
# mirror has no release V.
DFVM_SNAPSHOT_BASE_URL="${DFVM_SNAPSHOT_BASE_URL:-https://avalon.dragonflybsd.org/snapshots/x86_64/assets/releases}"

# ---------------------------------------------------------------------------
# Shared per-user cache (XDG). The base image lives here ONCE; every project
# clones from it. See docs/DESIGN.md for the full layout.
# ---------------------------------------------------------------------------

DFVM_DATA_DIR="${DFVM_DATA_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/dfvm}"
DFVM_CACHE_DIR="${DFVM_DATA_DIR}/cache"      # downloaded ISOs
DFVM_IMAGES_DIR="${DFVM_DATA_DIR}/images"    # golden base images
DFVM_VMS_DIR="${DFVM_DATA_DIR}/vms"          # per-project COW clones

# Derived paths for a given version.
dfvm_iso_path()        { echo "${DFVM_CACHE_DIR}/dfly-${1:-$DFVM_VERSION}.iso"; }
dfvm_base_image_path() { echo "${DFVM_IMAGES_DIR}/dfly-${1:-$DFVM_VERSION}-base.qcow2"; }

# Download URL for a given version. An explicit DFVM_DOWNLOAD_URL wins; otherwise
# derive it from the version so `build-base --version X` fetches the right ISO.
dfvm_download_url() {
    if [ -n "$DFVM_DOWNLOAD_URL" ]; then
        echo "$DFVM_DOWNLOAD_URL"
    else
        echo "https://mirror-master.dragonflybsd.org/iso-images/dfly-x86_64-${1:-$DFVM_VERSION}_REL.iso.bz2"
    fi
}

# Resolve the newest snapshot installer ISO by listing DFVM_SNAPSHOT_BASE_URL.
# Usage: dfvm_snapshot_latest_filename DEV|REL [VERSION]
# Snapshot filenames are DragonFly-x86_64-<YYYYMMDD>-<TAG>-v<ver>-<rev>-g<hash>.iso.bz2;
# <TAG> is DEV for the development branch and REL for a release branch. Pick the build
# with that tag (and version) with the highest date, tie-broken by git revision count.
# Echoes the bare filename; returns nonzero if the listing can't be fetched or none
# match (the trailing `grep .` turns "empty result" into a failure exit). Not `head
# -n1`: it may exit before `sort` has written everything, and with pipefail the
# resulting SIGPIPE would fail the lookup.
dfvm_snapshot_latest_filename() {
    curl -fsSL --max-time 60 "${DFVM_SNAPSHOT_BASE_URL}/" 2>/dev/null \
        | grep -oE "DragonFly-x86_64-[0-9]{8}-${1}-v[0-9a-zA-Z.]+-[0-9]+-g[0-9a-f]+\.iso\.bz2" \
        | grep -F -- "-v${2:+$2-}" \
        | sort -t- -k3,3r -k6,6nr \
        | sed -n 1p \
        | grep .
}

# True if the mirror's checksum list, which covers every release, has no ISO for
# version $1. False too if the list can't be fetched: then we don't know.
dfvm_not_released() {
    local url sums
    url="$(dfvm_download_url "$1")"
    sums="$(curl -fsSL --max-time 30 "${url%/*}/md5.txt" 2>/dev/null)" || return 1
    [[ "$sums" != *"(${url##*/})"* ]]
}

# True if the pidfile $1 names a live process that really is the QEMU we started
# with that pidfile. A pidfile outlives a host crash or reboot, after which its
# PID may belong to an unrelated process, so "the PID is alive" is not enough:
# the process must also carry our own `-pidfile <path>` on its command line.
#
# /proc has that as it is; but on DragonFlyBSD, if it is long, only the program's name.
# Then ask ps, in a locale that keeps it from escaping letters that aren't ASCII. (No
# `kill -0` first: a process under DragonFlyBSD's timeout(1) can't signal one outside.)
_pidfile_is_vm() {
    local pidfile="$1" pid args
    [ -f "$pidfile" ] || return 1
    pid="$(cat "$pidfile" 2>/dev/null)" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    args="$({ tr '\0' ' ' < "/proc/${pid}/cmdline"; } 2>/dev/null)" || args=""
    if [[ "$args" != *" -pidfile "* ]]; then
        args="$(LC_ALL=en_US.UTF-8 ps -ww -o args= -p "$pid" 2>/dev/null)" || return 1
        # Just "(name)" if the arguments are paged out. QEMU keeps its pidfile open.
        if [[ "$args" == "("*")" ]]; then
            [[ "$(fstat -p "$pid" 2>/dev/null)" == *" $pidfile "* ]]; return
        fi
        [[ "$args" == *" -pidfile "* ]] || return 1
    fi
    # The path may have spaces in it: it ends at the next option that
    # _boot_daemonized passes.
    args="${args#* -pidfile }"; args="${args%% -display none*}"
    # -ef also accepts another spelling of the same path (e.g. a symlink).
    [ "$args" = "$pidfile" ] || [ "$args" -ef "$pidfile" ]
}

# Echo the backing file recorded in qcow2 image $1 (empty if it has none). `-U`
# allows reading an image that a running VM holds locked.
_qcow2_backing() {
    qemu-img info -U --output=json "$1" 2>/dev/null \
        | grep -oE '"backing-filename": *"[^"]*"' | head -n1 \
        | sed -E 's/.*"backing-filename": *"([^"]*)".*/\1/' || true
}

# One-time migration from the pre-rename data dir (~/.local/share/dfly-vm) to the
# current one. It moves the whole tree, then repoints every COW clone's qcow2
# backing chain (disk -> provisioned -> base) and the BASE_IMAGE recorded in each
# runtime.env from the old absolute prefix to the new one — the clones reference
# their base/parents by absolute path, so a bare move would strand them.
#
# Runs only for the DEFAULT location, only when the new dir does not exist yet,
# and refuses while any legacy VM is running. No-op otherwise. Called from main()
# before any command that touches the cache.
_migrate_data_dir() {
    local default_new="${XDG_DATA_HOME:-${HOME}/.local/share}/dfvm"
    local old="${XDG_DATA_HOME:-${HOME}/.local/share}/dfly-vm"
    [ "$DFVM_DATA_DIR" = "$default_new" ] || return 0   # custom location: don't touch
    [ -d "$old" ] || return 0
    [ -e "$DFVM_DATA_DIR" ] && return 0

    # Refuse if a legacy VM is still running (its pidfile names a live process).
    local pf
    for pf in "$old"/vms/*/vm.pid "$old"/vms/*/*/vm.pid; do
        [ -f "$pf" ] || continue
        if _pidfile_is_vm "$pf"; then
            echo "error: a VM under the legacy dfly-vm data dir is still running." >&2
            echo "       stop it first (dfly-vm down) so dfvm can migrate the data dir." >&2
            return 1
        fi
    done

    # Repointing the qcow2 backing chains needs qemu-img; without it a bare move
    # would leave every clone pointing at a base that no longer exists, so skip.
    if ! command -v qemu-img >/dev/null 2>&1; then
        echo "warning: qemu-img not found; leaving legacy data at ${old}" >&2
        echo "         install qemu-utils and re-run to migrate to ${DFVM_DATA_DIR}." >&2
        return 0
    fi

    echo "Migrating data dir: ${old} -> ${DFVM_DATA_DIR}" >&2
    if ! mv "$old" "$DFVM_DATA_DIR"; then
        echo "error: failed to move ${old} -> ${DFVM_DATA_DIR}" >&2
        return 1
    fi

    # Repoint absolute backing paths still referencing the old prefix. `-u` is the
    # unsafe/quick mode: it rewrites the recorded backing filename only, with no
    # data I/O — correct here, since the bytes just moved with the tree.
    #
    # The `|| true` in _qcow2_backing is load-bearing: an image with no backing
    # file (a base image, or swap) makes its `grep` exit nonzero, which under the
    # caller's `set -e`/pipefail would abort the function *after* the move,
    # leaving a half-migrated tree. Best-effort repointing must never do that.
    local disk backing rest
    local -a files=()
    mapfile -t files < <(find "${DFVM_DATA_DIR}/vms" -name '*.qcow2' 2>/dev/null)
    for disk in "${files[@]}"; do
        backing="$(_qcow2_backing "$disk")"
        [ -n "$backing" ] || continue          # no backing (e.g. swap): nothing to fix
        case "$backing" in
            "$old"/*)
                rest="${backing#"$old"/}"
                qemu-img rebase -u -f qcow2 -F qcow2 -b "${DFVM_DATA_DIR}/${rest}" "$disk" \
                    || echo "warning: could not rebase backing of ${disk}" >&2
                ;;
        esac
    done

    # Rewrite absolute paths recorded in runtime.env (BASE_IMAGE=...).
    local rt
    mapfile -t files < <(find "${DFVM_DATA_DIR}/vms" -name runtime.env 2>/dev/null)
    for rt in "${files[@]}"; do
        # Not with sed -i, whose argument differs between GNU and BSD.
        { sed "s#${old}#${DFVM_DATA_DIR}#g" "$rt" > "${rt}.new" && mv "${rt}.new" "$rt"; } || true
    done

    echo "✓ migrated to ${DFVM_DATA_DIR}" >&2
}

# ---------------------------------------------------------------------------
# Project config (.dfvm.toml) — the consuming-project contract.
#
# A project may declare more than one VM. After load_project_config, the
# PROJECT-LEVEL config (defaults shared by every VM) is in CFG_*:
#   CFG_name, CFG_image_version, CFG_memory, CFG_cpus, CFG_swap_size,
#   CFG_ssh_port (optional; 0/empty => auto-allocate), CFG_sync_path,
#   CFG_provision, CFG_forward_ports (optional TOML array of "HOST:GUEST" TCP
#   forwards, e.g. ["8080:80","5432:5432"]; expanded into usermode hostfwd
#   clauses at boot — see lifecycle.sh), CFG_exclude.
# The same values are snapshotted into PCFG_* as the immutable project base.
#
# Declared VMs live in [vms.NAME] tables. Their names are collected into the
# DFVM_VMS_DECLARED array; each per-VM override key is stored as
# VMCFG_<name>_<key>. A project with NO [vms.*] tables behaves as a single VM
# named "default" built from the project-level config (backward compatible).
#
# _select_vm <name> overlays VMCFG_<name>_* onto the PCFG_* base to produce the
# effective CFG_* for that instance, then sets the per-VM paths. The associative
# array DFVM_TESTS[name]=command ([tests] table) stays project-level.
#
# Per-VM runtime paths (set by _set_project_paths PROJECT INSTANCE):
#   PROJECT_DIR, PROJECT_NAME, PROJECT_VMS_DIR, VM_NAME, VM_LABEL,
#   VM_HOME, VM_DISK, VM_SWAP, VM_SSH_KEY (shared per project),
#   VM_PID_FILE, VM_RUNTIME_ENV
# ---------------------------------------------------------------------------

declare -gA DFVM_TESTS
declare -ga DFVM_VMS_DECLARED

# Keys a [vms.NAME] table may override from the project-level config.
DFVM_OVERRIDE_KEYS="image_version memory cpus swap_size ssh_port sync_path provision forward_ports exclude"

# Keys accepted at the project (top) level: `name` plus everything a VM may
# override. Anything else is a typo and is rejected by _parse_toml.
DFVM_TOPLEVEL_KEYS="name ${DFVM_OVERRIDE_KEYS}"

# Keys whose value may be an array; stored as a comma-joined string.
DFVM_LIST_KEYS="forward_ports exclude"

# Walk up from $PWD to find the project root containing the config file. The
# legacy .dfly-vm.toml name is still accepted so projects don't have to rename in
# lockstep; .dfvm.toml wins if both are present in the same dir.
find_project_config() {
    local dir="${1:-$PWD}" name
    while [ "$dir" != "/" ]; do
        for name in .dfvm.toml .dfly-vm.toml; do
            if [ -f "${dir}/${name}" ]; then
                echo "${dir}/${name}"
                return 0
            fi
        done
        dir="$(dirname "$dir")"
    done
    return 1
}

# True if space-list $2 contains word $1 (whitespace-delimited exact match).
_word_in_list() { [[ " $2 " == *" $1 "* ]]; }

# Parse the quoted string that text $1 starts with. Sets TOML_VAL to its value and
# TOML_REST to whatever follows the closing quote; on failure returns 1 with the
# reason in TOML_ERR. "..." honors backslash escapes, '...' is taken literally.
_toml_string() {
    local s="$1" q="${1:0:1}" n="${#1}" i=1 c
    TOML_VAL=""; TOML_REST=""
    case "$s" in
        '"""'*|"'''"*) TOML_ERR="multi-line strings are not supported"; return 1 ;;
    esac
    while [ "$i" -lt "$n" ]; do
        c="${s:i:1}"
        if [ "$c" = "$q" ]; then
            TOML_REST="${s:i+1}"
            return 0
        fi
        if [ "$c" = "\\" ] && [ "$q" = '"' ]; then
            i=$((i + 1)); c="${s:i:1}"
            case "$c" in
                '"'|"\\") : ;;
                n) c=$'\n' ;;
                r) c=$'\r' ;;
                t) c=$'\t' ;;
                *) TOML_ERR="unsupported escape '\\${c}' (write '\\\\' for a backslash, or use a '...' string)"
                   return 1 ;;
            esac
        fi
        TOML_VAL+="$c"
        i=$((i + 1))
    done
    TOML_ERR="unterminated string"
    return 1
}

# True if $1 holds nothing but whitespace and/or a comment.
_toml_blank() { [[ "$1" =~ ^[[:space:]]*(#.*)?$ ]]; }

# Parse the array of strings/numbers that text $1 starts with, reading more lines
# from stdin (and advancing the caller's `lineno`) while it is still open. Sets
# TOML_VAL to the elements joined with commas — the form the list-valued keys are
# consumed in — and TOML_REST to what follows the `]`. Fails like _toml_string.
_toml_array() {
    local s="${1#[}" out="" item line want_comma=0
    while :; do
        while _toml_blank "$s"; do
            if ! IFS= read -r line && [ -z "$line" ]; then
                TOML_ERR="unterminated array"
                return 1
            fi
            lineno=$((lineno + 1))
            s="${line%$'\r'}"
        done
        s="${s#"${s%%[![:space:]]*}"}"   # ltrim
        case "$s" in
            ']'*)
                TOML_VAL="$out"; TOML_REST="${s:1}"
                return 0 ;;
            ,*)
                if [ "$want_comma" -eq 0 ]; then
                    TOML_ERR="unexpected ',' in array"
                    return 1
                fi
                want_comma=0; s="${s:1}"
                continue ;;
        esac
        if [ "$want_comma" -eq 1 ]; then
            TOML_ERR="expected ',' or ']' in array"
            return 1
        fi
        case "$s" in
            [\"\']*)
                _toml_string "$s" || return 1
                item="$TOML_VAL"; s="$TOML_REST" ;;
            *)
                if [[ ! "$s" =~ ^[A-Za-z0-9_.:+-]+ ]]; then
                    TOML_ERR="cannot parse array element"
                    return 1
                fi
                item="${BASH_REMATCH[0]}"; s="${s#"$item"}" ;;
        esac
        if [[ "$item" == *,* ]]; then
            TOML_ERR="array elements may not contain a comma"
            return 1
        fi
        out="${out:+${out},}${item}"
        want_comma=1
    done
}

# Minimal TOML subset parser (no deps): `key = value` pairs plus [tests] and
# [vms.NAME] tables. Values are strings ("..." or '...'), bare numbers/words, and
# — for the list-valued keys — arrays, which may span lines. Comments are allowed
# wherever TOML allows them. Anything not understood is an ERROR, never skipped: a
# line dropped here would silently change what a VM or a test does.
_parse_toml() {
    local file="$1" section="" line key val lineno=0
    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"                      # tolerate CRLF files
        line="${line#"${line%%[![:space:]]*}"}"   # ltrim
        [ -z "$line" ] && continue
        [ "${line:0:1}" = "#" ] && continue
        if [[ "$line" =~ ^\[[[:space:]]*([^][[:space:]]+)[[:space:]]*\][[:space:]]*(#.*)?$ ]]; then
            section="${BASH_REMATCH[1]}"
            # Only [tests] and [vms.NAME] tables are recognized; anything else
            # (e.g. a mistyped [test]) is rejected so it can't silently no-op.
            if [ "$section" = "tests" ]; then
                :
            elif [[ "$section" == vms.* ]]; then
                # Register the declared VM the first time its table appears.
                local vmn="${section#vms.}" x seen=0
                if [[ ! "$vmn" =~ ^[A-Za-z0-9_]+$ ]]; then
                    echo "error: ${file}:${lineno}: invalid VM name in [${section}]" >&2
                    echo "       VM names may use letters, digits, and underscores only." >&2
                    return 1
                fi
                for x in "${DFVM_VMS_DECLARED[@]}"; do [ "$x" = "$vmn" ] && seen=1; done
                [ "$seen" -eq 0 ] && DFVM_VMS_DECLARED+=("$vmn")
            else
                echo "error: ${file}:${lineno}: unknown section [${section}]" >&2
                echo "       expected [tests] or [vms.NAME]." >&2
                return 1
            fi
            continue
        fi
        if [[ ! "$line" =~ ^([A-Za-z0-9_-]+|\"[^\"\\]+\"|\'[^\']+\')[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            echo "error: ${file}:${lineno}: cannot parse: ${line}" >&2
            echo "       expected 'key = value', [tests] or [vms.NAME]." >&2
            return 1
        fi
        key="${BASH_REMATCH[1]}"
        val="${BASH_REMATCH[2]}"
        case "$key" in [\"\']*) key="${key:1:${#key}-2}" ;; esac

        # [tests] keys are arbitrary command names; config keys are validated
        # against their allowlist so a typo (e.g. `memroy`) fails loudly
        # instead of being silently dropped.
        if [[ "$section" == vms.* ]] && ! _word_in_list "$key" "$DFVM_OVERRIDE_KEYS"; then
            echo "error: ${file}:${lineno}: unknown key '${key}' in [${section}]" >&2
            echo "       a [vms.*] table may set: ${DFVM_OVERRIDE_KEYS}." >&2
            return 1
        elif [ -z "$section" ] && ! _word_in_list "$key" "$DFVM_TOPLEVEL_KEYS"; then
            echo "error: ${file}:${lineno}: unknown key '${key}'" >&2
            echo "       valid keys: ${DFVM_TOPLEVEL_KEYS}." >&2
            return 1
        fi

        TOML_ERR=""; TOML_REST=""
        case "$val" in
            [\"\']*)
                _toml_string "$val" || true ;;
            '['*)
                if [ "$section" = "tests" ] || ! _word_in_list "$key" "$DFVM_LIST_KEYS"; then
                    TOML_ERR="'${key}' does not take an array"
                else
                    _toml_array "$val" || true
                fi ;;
            *)
                val="${val%%#*}"                          # drop inline comment
                TOML_VAL="${val%"${val##*[![:space:]]}"}" ;;   # rtrim
        esac
        if [ -z "$TOML_ERR" ] && ! _toml_blank "$TOML_REST"; then
            TOML_ERR="unexpected text after the value: ${TOML_REST}"
        fi
        if [ -n "$TOML_ERR" ]; then
            echo "error: ${file}:${lineno}: ${key}: ${TOML_ERR}" >&2
            return 1
        fi

        if [ "$section" = "tests" ]; then
            DFVM_TESTS["$key"]="$TOML_VAL"
        elif [ -n "$section" ]; then
            printf -v "VMCFG_${section#vms.}_${key}" '%s' "$TOML_VAL"
        else
            printf -v "CFG_${key}" '%s' "$TOML_VAL"
        fi
    done < "$file"
}

# Reject project names that can't safely be a directory name. The name becomes a
# path component under DFVM_VMS_DIR (which `destroy` removes with rm -rf) and part
# of QEMU's comma-separated -drive option and of ssh's option string.
_validate_project_name() {
    local name="$1" bad=$'[][:space:][:cntrl:]/,"\'`$*?[\\\\]'
    if [ "$name" = "." ] || [ "$name" = ".." ] || [[ "$name" =~ $bad ]]; then
        echo "error: invalid project name '${name}'." >&2
        echo "       it may not contain spaces, slashes, commas, quotes or shell wildcards." >&2
        echo "       set a valid one with: name = \"my-project\" in .dfvm.toml" >&2
        return 1
    fi
}

# VM state is keyed by project name, so two directories resolving to the same name
# would silently share (and sync over, or destroy) each other's VMs. `up` records
# the owning directory; every command refuses to run from a different one. State
# whose owner no longer exists (the project was moved) or that holds no VM is free
# to be taken over by the next `up`.
_check_project_owner() {
    local owner d
    [ -f "$PROJECT_OWNER_FILE" ] || return 0
    owner="$(cat "$PROJECT_OWNER_FILE")"
    [ "$owner" = "$PROJECT_DIR" ] && return 0
    [ "$owner" -ef "$PROJECT_DIR" ] && return 0
    [ -f "${owner}/.dfvm.toml" ] || [ -f "${owner}/.dfly-vm.toml" ] || return 0
    for d in "$PROJECT_VMS_DIR"/*/; do
        [ -d "$d" ] || continue
        echo "error: project name '${PROJECT_NAME}' is already used by another directory:" >&2
        echo "       ${owner}" >&2
        echo "       set a different name = \"...\" in one of the two .dfvm.toml files, or, to" >&2
        echo "       hand its VMs over to this directory, remove ${PROJECT_OWNER_FILE}" >&2
        return 1
    done
    return 0
}

# Load the project's .dfvm.toml, apply defaults, set per-VM paths.
load_project_config() {
    local cfg
    if ! cfg="$(find_project_config)"; then
        echo "error: no .dfvm.toml found in $PWD or any parent." >&2
        echo "       see examples/.dfvm.toml for a template." >&2
        return 1
    fi
    PROJECT_DIR="$(dirname "$cfg")"

    # Reset then parse.
    CFG_name=""; CFG_image_version=""; CFG_memory=""; CFG_cpus=""
    CFG_swap_size=""; CFG_ssh_port=""; CFG_sync_path=""; CFG_provision=""
    CFG_exclude=""; CFG_forward_ports=""
    DFVM_TESTS=()
    DFVM_VMS_DECLARED=()
    _parse_toml "$cfg" || return 1

    # Project-level defaults (inherited by every VM unless a [vms.*] overrides).
    CFG_name="${CFG_name:-$(basename "$PROJECT_DIR")}"
    CFG_image_version="${CFG_image_version:-$DFVM_VERSION}"
    CFG_memory="${CFG_memory:-$DFVM_MEMORY}"
    CFG_cpus="${CFG_cpus:-$DFVM_CPUS}"
    CFG_swap_size="${CFG_swap_size:-$DFVM_SWAP_SIZE}"
    # Default the provision hook to .dfvm/provision.sh, but fall back to the
    # legacy .dfly-vm/ location if that is what the project still carries.
    if [ -z "$CFG_provision" ]; then
        CFG_provision=".dfvm/provision.sh"
        if [ ! -f "${PROJECT_DIR}/.dfvm/provision.sh" ] \
           && [ -f "${PROJECT_DIR}/.dfly-vm/provision.sh" ]; then
            CFG_provision=".dfly-vm/provision.sh"
        fi
    fi

    # Snapshot the project base into PCFG_* so _select_vm can re-derive the
    # effective CFG_* for each instance from a stable starting point (important
    # when operating on several VMs in one invocation, e.g. --all).
    local k cfgv
    for k in $DFVM_OVERRIDE_KEYS; do
        cfgv="CFG_${k}"
        printf -v "PCFG_${k}" '%s' "${!cfgv-}"
    done

    _validate_project_name "$CFG_name" || return 1
    PROJECT_NAME="$CFG_name"
    PROJECT_VMS_DIR="${DFVM_VMS_DIR}/${PROJECT_NAME}"
    PROJECT_OWNER_FILE="${PROJECT_VMS_DIR}/project-dir"   # written at `up`
    _check_project_owner || return 1
    _migrate_flat_layout || return 1
}

# Names of every VM this project addresses: the declared [vms.*] tables, or the
# implicit single "default" VM when none are declared.
project_instances() {
    if [ "${#DFVM_VMS_DECLARED[@]}" -gt 0 ]; then
        printf '%s\n' "${DFVM_VMS_DECLARED[@]}"
    else
        echo "default"
    fi
}

# True if $1 is a VM this project addresses.
instance_known() {
    local want="$1" n
    local -a names=()
    mapfile -t names < <(project_instances)
    for n in "${names[@]}"; do [ "$n" = "$want" ] && return 0; done
    return 1
}

# Compute the effective CFG_* for instance $1 by overlaying its VMCFG_* overrides
# onto the PCFG_* project base, then wire up its per-VM paths. Safe to call
# repeatedly (each call rebuilds CFG_* from the stable PCFG_* base).
_select_vm() {
    local name="$1" k pv ov
    for k in $DFVM_OVERRIDE_KEYS; do
        pv="PCFG_${k}"; ov="VMCFG_${name}_${k}"
        if [ -n "${!ov+x}" ]; then
            printf -v "CFG_${k}" '%s' "${!ov}"
        else
            printf -v "CFG_${k}" '%s' "${!pv-}"
        fi
    done
    _set_project_paths "$PROJECT_NAME" "$name"
}

_set_project_paths() {
    PROJECT_NAME="$1"
    VM_NAME="$2"
    VM_LABEL="${PROJECT_NAME}/${VM_NAME}"
    PROJECT_VMS_DIR="${DFVM_VMS_DIR}/${PROJECT_NAME}"
    VM_HOME="${PROJECT_VMS_DIR}/${VM_NAME}"
    VM_DISK="${VM_HOME}/disk.qcow2"
    VM_SWAP="${VM_HOME}/swap.qcow2"
    VM_SSH_KEY="${PROJECT_VMS_DIR}/id_ed25519"   # shared by every VM in the project
    VM_PID_FILE="${VM_HOME}/vm.pid"
    VM_RUNTIME_ENV="${VM_HOME}/runtime.env"   # written at `up`: SSH_PORT, PROVISIONED
}

# Migrate a pre-multi-VM project (state directly under $DFVM_VMS_DIR/<project>/)
# into the new per-VM layout by relocating it under a "default/" instance. The
# shared SSH key already sits at the project root, which is its new home, so it
# stays put. No-op for already-migrated or never-created projects.
_migrate_flat_layout() {
    local pdir="$PROJECT_VMS_DIR"
    [ -f "${pdir}/disk.qcow2" ] || return 0    # not the old flat layout
    [ -d "${pdir}/default" ] && return 0       # already migrated
    if _pidfile_is_vm "${pdir}/vm.pid"; then
        echo "error: '${PROJECT_NAME}' uses the old single-VM layout and is running." >&2
        echo "       run 'dfvm down' first so it can be migrated to the per-VM layout." >&2
        return 1
    fi
    echo "Migrating '${PROJECT_NAME}' to the per-VM layout (-> default/)..." >&2
    mkdir -p "${pdir}/default"
    local f
    for f in disk.qcow2 swap.qcow2 provisioned.qcow2 runtime.env vm.pid keyinstall.iso; do
        [ -e "${pdir}/${f}" ] && mv "${pdir}/${f}" "${pdir}/default/"
    done
    return 0   # never leak the loop's final test result (set -e safety)
}

# Set the array SSH_OPTS to the ssh options for reaching a project VM on port $1.
# (An array, because the key's path may contain spaces.)
# Interactive variant: allows a password fallback so a human can still log in
# (used by `dfvm ssh`).
dfvm_ssh_opts() {
    SSH_OPTS=(-p "$1" -i "$VM_SSH_KEY" -o StrictHostKeyChecking=no
              -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
}

# Non-interactive variant for scripted SSH (wait-for-ssh, graceful stop, provision,
# sync, test). Adds BatchMode=yes so a key-auth failure fails fast instead of
# blocking on a password prompt at /dev/tty (ConnectTimeout covers only connect,
# not the auth phase). A guest that has not answered for two minutes, for example since
# its kernel panicked, ends the connection. LogLevel leaves out the "Permanently added"
# that would come with every command.
dfvm_ssh_opts_batch() {
    dfvm_ssh_opts "$1"
    SSH_OPTS+=(-o BatchMode=yes -o LogLevel=ERROR
               -o ServerAliveInterval=15 -o ServerAliveCountMax=8)
}
