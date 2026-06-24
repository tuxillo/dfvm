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
# After load_project_config, the following are set:
#   CFG_name, CFG_image_version, CFG_memory, CFG_cpus, CFG_swap_size,
#   CFG_ssh_port (optional; 0/empty => auto-allocate), CFG_sync_path,
#   CFG_provision, CFG_forward_ports (optional TOML array of "HOST:GUEST" TCP
#   forwards, e.g. ["8080:80","5432:5432"]; expanded into usermode hostfwd
#   clauses at boot — see lifecycle.sh)
# and the associative array DFLY_TESTS[name]=command for the [tests] table.
#
# Per-VM runtime paths (set by _set_project_paths):
#   PROJECT_DIR, PROJECT_NAME, VM_HOME, VM_DISK, VM_SWAP, VM_SSH_KEY,
#   VM_PID_FILE, VM_RUNTIME_ENV
# ---------------------------------------------------------------------------

declare -gA DFLY_TESTS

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

# Minimal TOML subset parser: `key = "value"` / `key = 4`, and a [tests] table.
# Intentionally tiny (no deps). Full-line comments (#...) and blank lines ignored,
# as are inline comments after a value (a `#` inside a quoted string is kept).
_parse_toml() {
    local file="$1" section="" line key val
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"   # ltrim
        [ -z "$line" ] && continue
        [ "${line:0:1}" = "#" ] && continue
        if [[ "$line" =~ ^\[(.+)\]$ ]]; then
            section="${BASH_REMATCH[1]}"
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
            if [ "$section" = "tests" ]; then
                DFLY_TESTS["$key"]="$val"
            else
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
    _parse_toml "$cfg"

    # Defaults.
    CFG_name="${CFG_name:-$(basename "$PROJECT_DIR")}"
    CFG_image_version="${CFG_image_version:-$DFLY_VERSION}"
    CFG_memory="${CFG_memory:-$DFLY_MEMORY}"
    CFG_cpus="${CFG_cpus:-$DFLY_CPUS}"
    CFG_swap_size="${CFG_swap_size:-$DFLY_SWAP_SIZE}"
    CFG_provision="${CFG_provision:-.dfly-vm/provision.sh}"

    _set_project_paths "$CFG_name"
}

_set_project_paths() {
    PROJECT_NAME="$1"
    VM_HOME="${DFLY_VMS_DIR}/${PROJECT_NAME}"
    VM_DISK="${VM_HOME}/disk.qcow2"
    VM_SWAP="${VM_HOME}/swap.qcow2"
    VM_SSH_KEY="${VM_HOME}/id_ed25519"
    VM_PID_FILE="${VM_HOME}/vm.pid"
    VM_RUNTIME_ENV="${VM_HOME}/runtime.env"   # written at `up`: SSH_PORT, PROVISIONED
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
