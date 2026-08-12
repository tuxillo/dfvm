#!/usr/bin/env bash
# dfly-vm — configuration & cache layout.
#
# Sourced by bin/dfly-vm. Defines:
#   - global defaults (overridable via environment)
#   - the shared per-user cache layout (XDG)
#   - project config discovery + parsing (.dfly-vm.toml)
#
# This file defines the INTERFACE. The lifecycle/build implementations in
# build-base.sh and lifecycle.sh consume the variables set here.

# ---------------------------------------------------------------------------
# Global defaults (environment-overridable)
# ---------------------------------------------------------------------------

# DragonFlyBSD release. New images at https://mirror-master.dragonflybsd.org/iso-images/
DFLY_VERSION="${DFLY_VERSION:-6.4.2}"

# Resource defaults (a project's .dfly-vm.toml overrides these per-VM).
DFLY_MEMORY="${DFLY_MEMORY:-8G}"
DFLY_CPUS="${DFLY_CPUS:-4}"
DFLY_DISK_SIZE="${DFLY_DISK_SIZE:-40G}"   # base image disk size (build-base only)
DFLY_SWAP_SIZE="${DFLY_SWAP_SIZE:-4G}"

# Installer download (bzip2-compressed ISO). Leave unset to derive per-version
# via dfly_download_url(); set explicitly to override the mirror/URL entirely.
DFLY_DOWNLOAD_URL="${DFLY_DOWNLOAD_URL:-}"

# Snapshot channel: directory of the latest DEV builds. Unlike a release, a
# snapshot filename embeds a build date + git revision, so the exact ISO is
# discovered by listing this directory (dfly_snapshot_latest_filename) rather
# than derived from a version. `build-base --snapshot` consumes this to build a
# rolling base under the "snapshot" alias (dfly-snapshot-base.qcow2).
DFLY_SNAPSHOT_BASE_URL="${DFLY_SNAPSHOT_BASE_URL:-https://avalon.dragonflybsd.org/snapshots/x86_64/assets/releases}"

# ---------------------------------------------------------------------------
# Shared per-user cache (XDG). The base image lives here ONCE; every project
# clones from it. See docs/DESIGN.md for the full layout.
# ---------------------------------------------------------------------------

DFLY_DATA_DIR="${DFLY_DATA_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/dfly-vm}"
DFLY_CACHE_DIR="${DFLY_DATA_DIR}/cache"      # downloaded ISOs
DFLY_IMAGES_DIR="${DFLY_DATA_DIR}/images"    # golden base images
DFLY_VMS_DIR="${DFLY_DATA_DIR}/vms"          # per-project COW clones

# Derived paths for a given version.
dfly_iso_path()        { echo "${DFLY_CACHE_DIR}/dfly-${1:-$DFLY_VERSION}.iso"; }
dfly_base_image_path() { echo "${DFLY_IMAGES_DIR}/dfly-${1:-$DFLY_VERSION}-base.qcow2"; }

# Download URL for a given version. An explicit DFLY_DOWNLOAD_URL wins; otherwise
# derive it from the version so `build-base --version X` fetches the right ISO.
dfly_download_url() {
    if [ -n "$DFLY_DOWNLOAD_URL" ]; then
        echo "$DFLY_DOWNLOAD_URL"
    else
        echo "https://mirror-master.dragonflybsd.org/iso-images/dfly-x86_64-${1:-$DFLY_VERSION}_REL.iso.bz2"
    fi
}

# Resolve the newest snapshot installer ISO by listing DFLY_SNAPSHOT_BASE_URL.
# Snapshot filenames are DragonFly-x86_64-<YYYYMMDD>-<TAG>-v<ver>-<rev>-g<hash>.iso.bz2;
# pick the highest build date, tie-broken by git revision count. Echoes the bare
# filename; returns nonzero if the listing can't be fetched or none match (the
# trailing `grep .` turns "empty result" into a failure exit).
dfly_snapshot_latest_filename() {
    curl -fsSL --max-time 60 "${DFLY_SNAPSHOT_BASE_URL}/" 2>/dev/null \
        | grep -oE 'DragonFly-x86_64-[0-9]{8}-[A-Z]+-v[0-9.]+-[0-9]+-g[0-9a-f]+\.iso\.bz2' \
        | sort -t- -k3,3r -k6,6nr \
        | head -n1 \
        | grep .
}

# ---------------------------------------------------------------------------
# Project config (.dfly-vm.toml) — the consuming-project contract.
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
# DFLY_VMS_DECLARED array; each per-VM override key is stored as
# VMCFG_<name>_<key>. A project with NO [vms.*] tables behaves as a single VM
# named "default" built from the project-level config (backward compatible).
#
# _select_vm <name> overlays VMCFG_<name>_* onto the PCFG_* base to produce the
# effective CFG_* for that instance, then sets the per-VM paths. The associative
# array DFLY_TESTS[name]=command ([tests] table) stays project-level.
#
# Per-VM runtime paths (set by _set_project_paths PROJECT INSTANCE):
#   PROJECT_DIR, PROJECT_NAME, PROJECT_VMS_DIR, VM_NAME, VM_LABEL,
#   VM_HOME, VM_DISK, VM_SWAP, VM_SSH_KEY (shared per project),
#   VM_PID_FILE, VM_RUNTIME_ENV
# ---------------------------------------------------------------------------

declare -gA DFLY_TESTS
declare -ga DFLY_VMS_DECLARED

# Keys a [vms.NAME] table may override from the project-level config.
DFLY_VM_OVERRIDE_KEYS="image_version memory cpus swap_size ssh_port sync_path provision forward_ports exclude"

# Keys accepted at the project (top) level: `name` plus everything a VM may
# override. Anything else is a typo and is rejected by _parse_toml.
DFLY_TOPLEVEL_KEYS="name ${DFLY_VM_OVERRIDE_KEYS}"

# Walk up from $PWD to find the project root containing .dfly-vm.toml.
find_project_config() {
    local dir="${1:-$PWD}"
    while [ "$dir" != "/" ]; do
        if [ -f "${dir}/.dfly-vm.toml" ]; then
            echo "${dir}/.dfly-vm.toml"
            return 0
        fi
        dir="$(dirname "$dir")"
    done
    return 1
}

# True if space-list $2 contains word $1 (whitespace-delimited exact match).
_word_in_list() { [[ " $2 " == *" $1 "* ]]; }

# Minimal TOML subset parser: `key = "value"` / `key = 4`, and a [tests] table.
# Intentionally tiny (no deps). Full-line comments (#...) and blank lines ignored,
# as are inline comments after a value (a `#` inside a quoted string is kept).
# Unknown sections/keys are rejected (see the allowlists) so typos fail loudly.
_parse_toml() {
    local file="$1" section="" line key val lineno=0
    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        line="${line#"${line%%[![:space:]]*}"}"   # ltrim
        [ -z "$line" ] && continue
        [ "${line:0:1}" = "#" ] && continue
        if [[ "$line" =~ ^\[(.+)\]$ ]]; then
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
                for x in "${DFLY_VMS_DECLARED[@]}"; do [ "$x" = "$vmn" ] && seen=1; done
                [ "$seen" -eq 0 ] && DFLY_VMS_DECLARED+=("$vmn")
            else
                echo "error: ${file}:${lineno}: unknown section [${section}]" >&2
                echo "       expected [tests] or [vms.NAME]." >&2
                return 1
            fi
            continue
        fi
        if [[ "$line" =~ ^([A-Za-z0-9_]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            val="${BASH_REMATCH[2]}"
            if [ "${val:0:1}" = '"' ]; then
                val="${val#\"}"        # drop opening quote
                val="${val%%\"*}"      # keep up to closing quote (drops inline comment)
            else
                val="${val%%#*}"                          # drop inline comment
                val="${val%"${val##*[![:space:]]}"}"      # rtrim
            fi
            # [tests] keys are arbitrary command names; config keys are validated
            # against their allowlist so a typo (e.g. `memroy`) fails loudly
            # instead of being silently dropped.
            if [ "$section" = "tests" ]; then
                DFLY_TESTS["$key"]="$val"
            elif [[ "$section" == vms.* ]]; then
                if ! _word_in_list "$key" "$DFLY_VM_OVERRIDE_KEYS"; then
                    echo "error: ${file}:${lineno}: unknown key '${key}' in [${section}]" >&2
                    echo "       a [vms.*] table may set: ${DFLY_VM_OVERRIDE_KEYS}." >&2
                    return 1
                fi
                printf -v "VMCFG_${section#vms.}_${key}" '%s' "$val"
            else
                if ! _word_in_list "$key" "$DFLY_TOPLEVEL_KEYS"; then
                    echo "error: ${file}:${lineno}: unknown key '${key}'" >&2
                    echo "       valid keys: ${DFLY_TOPLEVEL_KEYS}." >&2
                    return 1
                fi
                printf -v "CFG_${key}" '%s' "$val"
            fi
        fi
    done < "$file"
}

# Load the project's .dfly-vm.toml, apply defaults, set per-VM paths.
load_project_config() {
    local cfg
    if ! cfg="$(find_project_config)"; then
        echo "error: no .dfly-vm.toml found in $PWD or any parent." >&2
        echo "       see examples/.dfly-vm.toml for a template." >&2
        return 1
    fi
    PROJECT_DIR="$(dirname "$cfg")"

    # Reset then parse.
    CFG_name=""; CFG_image_version=""; CFG_memory=""; CFG_cpus=""
    CFG_swap_size=""; CFG_ssh_port=""; CFG_sync_path=""; CFG_provision=""
    CFG_exclude=""; CFG_forward_ports=""
    DFLY_TESTS=()
    DFLY_VMS_DECLARED=()
    _parse_toml "$cfg" || return 1

    # Project-level defaults (inherited by every VM unless a [vms.*] overrides).
    CFG_name="${CFG_name:-$(basename "$PROJECT_DIR")}"
    CFG_image_version="${CFG_image_version:-$DFLY_VERSION}"
    CFG_memory="${CFG_memory:-$DFLY_MEMORY}"
    CFG_cpus="${CFG_cpus:-$DFLY_CPUS}"
    CFG_swap_size="${CFG_swap_size:-$DFLY_SWAP_SIZE}"
    CFG_provision="${CFG_provision:-.dfly-vm/provision.sh}"

    # Snapshot the project base into PCFG_* so _select_vm can re-derive the
    # effective CFG_* for each instance from a stable starting point (important
    # when operating on several VMs in one invocation, e.g. --all).
    local k cfgv
    for k in $DFLY_VM_OVERRIDE_KEYS; do
        cfgv="CFG_${k}"
        printf -v "PCFG_${k}" '%s' "${!cfgv-}"
    done

    PROJECT_NAME="$CFG_name"
    PROJECT_VMS_DIR="${DFLY_VMS_DIR}/${PROJECT_NAME}"
    _migrate_flat_layout || return 1
}

# Names of every VM this project addresses: the declared [vms.*] tables, or the
# implicit single "default" VM when none are declared.
project_instances() {
    if [ "${#DFLY_VMS_DECLARED[@]}" -gt 0 ]; then
        printf '%s\n' "${DFLY_VMS_DECLARED[@]}"
    else
        echo "default"
    fi
}

# True if $1 is a VM this project addresses.
instance_known() {
    local want="$1" n
    while IFS= read -r n; do [ "$n" = "$want" ] && return 0; done < <(project_instances)
    return 1
}

# Compute the effective CFG_* for instance $1 by overlaying its VMCFG_* overrides
# onto the PCFG_* project base, then wire up its per-VM paths. Safe to call
# repeatedly (each call rebuilds CFG_* from the stable PCFG_* base).
_select_vm() {
    local name="$1" k pv ov
    for k in $DFLY_VM_OVERRIDE_KEYS; do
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
    PROJECT_VMS_DIR="${DFLY_VMS_DIR}/${PROJECT_NAME}"
    VM_HOME="${PROJECT_VMS_DIR}/${VM_NAME}"
    VM_DISK="${VM_HOME}/disk.qcow2"
    VM_SWAP="${VM_HOME}/swap.qcow2"
    VM_SSH_KEY="${PROJECT_VMS_DIR}/id_ed25519"   # shared by every VM in the project
    VM_PID_FILE="${VM_HOME}/vm.pid"
    VM_RUNTIME_ENV="${VM_HOME}/runtime.env"   # written at `up`: SSH_PORT, PROVISIONED
}

# Migrate a pre-multi-VM project (state directly under $DFLY_VMS_DIR/<project>/)
# into the new per-VM layout by relocating it under a "default/" instance. The
# shared SSH key already sits at the project root, which is its new home, so it
# stays put. No-op for already-migrated or never-created projects.
_migrate_flat_layout() {
    local pdir="$PROJECT_VMS_DIR"
    [ -f "${pdir}/disk.qcow2" ] || return 0    # not the old flat layout
    [ -d "${pdir}/default" ] && return 0       # already migrated
    if [ -f "${pdir}/vm.pid" ] && kill -0 "$(cat "${pdir}/vm.pid" 2>/dev/null)" 2>/dev/null; then
        echo "error: '${PROJECT_NAME}' uses the old single-VM layout and is running." >&2
        echo "       run 'dfly-vm down' first so it can be migrated to the per-VM layout." >&2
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

# SSH option string for reaching a project VM (depends on runtime SSH_PORT).
# Interactive variant: allows a password fallback so a human can still log in
# (used by `dfly-vm ssh`).
dfly_ssh_opts() {
    echo "-p ${1} -i ${VM_SSH_KEY} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5"
}

# Non-interactive variant for scripted SSH (wait-for-ssh, graceful stop, provision,
# sync, test). Adds BatchMode=yes so a key-auth failure fails fast instead of
# blocking on a password prompt at /dev/tty (ConnectTimeout covers only connect,
# not the auth phase).
dfly_ssh_opts_batch() {
    echo "$(dfly_ssh_opts "$1") -o BatchMode=yes"
}
