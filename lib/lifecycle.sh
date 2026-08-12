#!/usr/bin/env bash
# dfly-vm — per-project ephemeral VM lifecycle (Layer 2).
#
# Each command runs inside a project dir; load_project_config() has already set
# CFG_* and the per-VM paths (VM_HOME, VM_DISK, VM_SWAP, VM_SSH_KEY,
# VM_PID_FILE, VM_RUNTIME_ENV) before these are called.
#
# Adapted from go-synth start-vm.sh / stop-vm.sh / restore-vm.sh / destroy-vm.sh.
# The COW clone primitive (qemu-img create -f qcow2 -F qcow2 -b <backing> <disk>)
# and the virtio-scsi disk+swap boot layout are preserved verbatim. Key changes
# from go-synth:
#   - no hardcoded 2222: a free port is auto-allocated and persisted per project
#   - the per-project SSH key is injected on first boot via a PFI ISO
#   - "restore" resets to this project's provisioned snapshot, not a global image
#   - destroy never touches the shared base image

# CFG_* (CFG_memory, CFG_cpus, CFG_swap_size, CFG_image_version, CFG_provision,
# CFG_sync_path, ...) are assigned dynamically by load_project_config() in
# config.sh via `printf -v`, which shellcheck cannot trace across the source.
# shellcheck disable=SC2154

# Per-project provisioned snapshot (sibling overlay on the base; the live disk
# is restored from this by `restore`). Derived from VM_HOME.
_provisioned_image() { echo "${VM_HOME}/provisioned.qcow2"; }

# --- helpers ---------------------------------------------------------------

# True if TCP port $1 looks free on the host. Uses `ss` when available; otherwise
# falls back to a bash /dev/tcp connect probe (a port we can connect to is in
# use). Never silently reports "free" just because a probe tool is missing — the
# bind-retry in _boot_with_free_port is the final authority on actual freeness.
_port_free() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ! ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}\$"
        return
    fi
    # No ss: connect-probe localhost. A successful connect => something listening.
    if ( exec 3<>"/dev/tcp/127.0.0.1/${port}" ) 2>/dev/null; then
        return 1
    fi
    return 0
}

# Echo a free TCP port for SSH forwarding. Probes with ss, incrementing from
# 2222 so multiple project VMs can run at once without colliding.
_alloc_ssh_port() {
    local p=2222
    while [ "$p" -lt 65536 ]; do
        if _port_free "$p"; then echo "$p"; return 0; fi
        p=$((p + 1))
    done
    return 1
}

# Read VM_RUNTIME_ENV (SSH_PORT, PROVISIONED, ...) if present. Reset first so a
# previous instance's values never leak into the next when several VMs are
# handled in one invocation (e.g. --all).
_load_runtime() {
    SSH_PORT=""; PROVISIONED=""; KEYED=""; IMAGE_VERSION=""; BASE_IMAGE=""
    if [ -f "$VM_RUNTIME_ENV" ]; then
        # shellcheck disable=SC1090
        source "$VM_RUNTIME_ENV"
    fi
}

# Persist runtime state. SSH_PORT and PROVISIONED come from args; KEYED,
# IMAGE_VERSION and BASE_IMAGE are taken from the current globals (set by cmd_up)
# so they survive across the port re-allocations within a single `up`.
_write_runtime() {
    local port="$1" provisioned="$2"
    mkdir -p "$VM_HOME"
    SSH_PORT="$port"
    PROVISIONED="$provisioned"
    cat > "$VM_RUNTIME_ENV" <<EOF
SSH_PORT="${SSH_PORT}"
PROVISIONED="${PROVISIONED}"
KEYED="${KEYED:-0}"
IMAGE_VERSION="${IMAGE_VERSION:-}"
BASE_IMAGE="${BASE_IMAGE:-}"
EOF
}

_is_running() {
    [ -f "$VM_PID_FILE" ] && kill -0 "$(cat "$VM_PID_FILE")" 2>/dev/null
}

# Expand CFG_forward_ports into QEMU usermode hostfwd clauses, one per entry.
# Usermode (SLIRP) is the only transport, so a guest port is reachable from the
# host only if it is forwarded here at boot. Accepts the TOML-array form
# (["8080:80","5432:5432"]) or a bare space/comma-separated list; each entry is
# TCP HOST:GUEST, both numeric. Echoes ",hostfwd=tcp::H-:G,..." (empty if none).
# A malformed entry aborts (returns 1) so a typo fails the boot loudly instead of
# silently dropping the forward. Call once before _boot_with_free_port.
_forward_hostfwd_args() {
    local raw="${CFG_forward_ports:-}" entry host guest out=""
    raw="${raw#[}"; raw="${raw%]}"        # drop optional surrounding [ ]
    raw="${raw//,/ }"                      # commas -> spaces
    raw="${raw//\"/}"                      # drop quotes
    for entry in $raw; do
        [ -z "$entry" ] && continue
        host="${entry%%:*}"; guest="${entry##*:}"
        if [ "$host" = "$entry" ] || [ -z "$host" ] || [ -z "$guest" ] \
           || [ -n "${host//[0-9]/}" ] || [ -n "${guest//[0-9]/}" ]; then
            echo "error: invalid forward_ports entry '${entry}'" >&2
            echo "       want TCP HOST:GUEST with numeric ports, e.g. 8080:80" >&2
            return 1
        fi
        out="${out},hostfwd=tcp::${host}-:${guest}"
    done
    printf '%s' "$out"
}

# Verify every CFG_forward_ports HOST port is free on the host before boot, so a
# collision (commonly two of this project's VMs claiming the same host port)
# fails here with the offending port named — instead of surfacing 8 boot attempts
# later as a misleading "could not bind a free SSH port" (the SSH port is
# auto-allocated and never the real cause). Assumes CFG_forward_ports already
# validated by _forward_hostfwd_args. Returns 1 on the first busy port.
_check_forward_ports_free() {
    local raw="${CFG_forward_ports:-}" entry host
    raw="${raw#[}"; raw="${raw%]}"
    raw="${raw//,/ }"
    raw="${raw//\"/}"
    for entry in $raw; do
        [ -z "$entry" ] && continue
        host="${entry%%:*}"
        if ! _port_free "$host"; then
            echo "error: forward_ports host port ${host} is already in use on this host." >&2
            echo "       another process or VM holds it — give this VM its own host port" >&2
            echo "       (two VMs in one project must not share a forward_ports host port)." >&2
            return 1
        fi
    done
    return 0
}

# Boot the clone daemonized with SSH forwarded to $1, plus any project port
# forwards in $2 (a ",hostfwd=..." string from _forward_hostfwd_args, passed
# explicitly rather than via a dynamically-scoped global so the coupling is
# visible). virtio-scsi disk (lun0) + swap (lun1), exactly as go-synth start-vm.sh.
_boot_daemonized() {
    local port="$1" fwd="${2:-}"
    if [ ! -f "$VM_SWAP" ]; then
        qemu-img create -f qcow2 "$VM_SWAP" "$CFG_swap_size" >/dev/null
    fi
    qemu-system-x86_64 \
        -enable-kvm \
        -cpu host \
        -m "${CFG_memory}" \
        -smp "${CFG_cpus}" \
        -device virtio-scsi-pci,id=scsi0 \
        -drive file="${VM_DISK}",if=none,format=qcow2,cache=none,id=myscsi \
        -device scsi-hd,drive=myscsi,bus=scsi0.0,lun=0 \
        -drive file="${VM_SWAP}",if=none,format=qcow2,cache=none,id=swapscsi \
        -device scsi-hd,drive=swapscsi,bus=scsi0.0,lun=1 \
        -net nic,model=virtio \
        -net user,hostfwd=tcp::"${port}"-:22"${fwd}" \
        -daemonize \
        -pidfile "${VM_PID_FILE}" \
        -display none
    [ -f "$VM_PID_FILE" ]
}

# Boot daemonized, forwarding project ports from $1 (a hostfwd string). Sets
# BOOT_PORT on success.
#
# If the project/VM pins ssh_port (CFG_ssh_port set and non-zero), that exact
# port is used — a single attempt with a clear error if it can't bind (retrying
# a pinned port is pointless). Otherwise a free port is auto-allocated, retrying
# if QEMU can't bind: the bind is the only authoritative free-port test, so this
# closes the probe→bind TOCTOU window (incl. two concurrent `up`s racing a port).
_boot_with_free_port() {
    local fwd="${1:-}"

    if [ -n "${CFG_ssh_port:-}" ] && [ "${CFG_ssh_port}" != "0" ]; then
        rm -f "$VM_PID_FILE"
        _write_runtime "$CFG_ssh_port" "${PROVISIONED:-0}"
        if _boot_daemonized "$CFG_ssh_port" "$fwd"; then
            BOOT_PORT="$CFG_ssh_port"
            return 0
        fi
        rm -f "$VM_PID_FILE"
        echo "error: could not bind pinned ssh_port ${CFG_ssh_port} — is it already in use?" >&2
        echo "       clear ssh_port in .dfly-vm.toml to auto-allocate, or pick a free port." >&2
        return 1
    fi

    local port _
    for _ in 1 2 3 4 5 6 7 8; do
        port="$(_alloc_ssh_port)" || return 1
        rm -f "$VM_PID_FILE"            # ensure the pidfile reflects this attempt
        _write_runtime "$port" "${PROVISIONED:-0}"
        if _boot_daemonized "$port" "$fwd"; then
            BOOT_PORT="$port"
            return 0
        fi
        rm -f "$VM_PID_FILE"
    done
    return 1
}

# One-shot console boot that auto-runs a PFI ISO and powers off. Used on a fresh
# clone to inject the per-project SSH public key (mirrors run-phase phase 2's
# device layout). Returns when QEMU exits (i.e. the guest powered off).
_boot_keyinstall() {
    local key_iso="$1" rc
    set +e
    qemu-system-x86_64 \
        -display none \
        -serial stdio \
        -monitor none \
        -m "${CFG_memory}" \
        -smp "${CFG_cpus}" \
        -machine accel=kvm \
        -cpu host \
        -net nic,model=virtio \
        -net user \
        -device virtio-scsi-pci,id=scsi0 \
        -drive file="${VM_DISK}",if=none,format=qcow2,cache=none,id=myscsi \
        -device scsi-hd,drive=myscsi,bus=scsi0.0 \
        -drive file="${key_iso}",media=cdrom
    rc=$?
    set -e
    return "$rc"
}

# Wait up to ~60s for SSH on port $1. 0 on success.
_wait_for_ssh() {
    local port="$1" i
    for i in $(seq 1 60); do
        # shellcheck disable=SC2046
        if ssh $(dfly_ssh_opts_batch "$port") -o ConnectTimeout=1 \
            root@localhost "echo connected" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        if [ $((i % 10)) -eq 0 ]; then
            echo "   still waiting for SSH... (${i}s)"
        fi
    done
    return 1
}

# Stop the VM, quiet if already stopped. Prefer a clean in-guest poweroff so the
# guest flushes its filesystem (critical: a bare SIGKILL of QEMU loses unsynced
# writes, e.g. the provision hook's changes). Falls back to SIGTERM then SIGKILL.
# $1=force (1 => skip the graceful guest poweroff and signal immediately).
_stop_vm() {
    local force="${1:-0}"
    [ -f "$VM_PID_FILE" ] || return 0
    local pid
    pid="$(cat "$VM_PID_FILE")"
    if ! kill -0 "$pid" 2>/dev/null; then
        rm -f "$VM_PID_FILE"
        return 0
    fi

    if [ "$force" != "1" ]; then
        # Graceful guest shutdown flushes the filesystem before powering off.
        # BatchMode (dfly_ssh_opts_batch) makes this fail fast if SSH is
        # unreachable instead of blocking on a password prompt.
        local port=""
        if [ -f "$VM_RUNTIME_ENV" ]; then
            # shellcheck disable=SC1090
            port="$(. "$VM_RUNTIME_ENV"; echo "${SSH_PORT:-}")"
        fi
        if [ -n "$port" ]; then
            # shellcheck disable=SC2046
            ssh $(dfly_ssh_opts_batch "$port") root@localhost 'sync; poweroff' >/dev/null 2>&1 || true
        fi
        local _
        for _ in $(seq 1 20); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 1
        done
    fi

    # Escalate if still alive (or immediately, when forced).
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        local _
        for _ in $(seq 1 10); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 1
        done
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null || true
        sleep 1
    fi
    rm -f "$VM_PID_FILE"
}

# Build the PFI key-install ISO carrying this project's SSH public key.
_make_keyinstall_iso() {
    local out="$1" data_dir
    data_dir="${VM_HOME}/keyinstall-data"
    mkdir -p "$data_dir"
    cp "${VM_SSH_KEY}.pub" "${data_dir}/ssh_key.pub"
    "${DFLY_VM_ROOT}/lib/installer/make-phase-iso.sh" \
        "${DFLY_VM_ROOT}/lib/installer/keyinstall.sh" "$out" "$data_dir" >/dev/null
    rm -rf "$data_dir"
}

# --- VM selection / dispatch ----------------------------------------------

# Consume LEADING VM-selector flags (-n/--vm NAME, --all) from a command's
# args, leaving the rest (command-specific flags, ssh/test passthrough) intact.
# Only leading flags are taken, so `dfly-vm ssh -n web uname -n` forwards the
# trailing `-n` to the guest. Sets SELECTED_VM, ALL_VMS, and the SEL_REST array.
declare -ga SEL_REST
_parse_selector() {
    SELECTED_VM=""; ALL_VMS=0; SEL_REST=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -n|--vm)
                if [ "$#" -lt 2 ]; then
                    echo "error: ${1} needs a VM name" >&2
                    return 1
                fi
                SELECTED_VM="$2"; shift 2 ;;
            --all) ALL_VMS=1; shift ;;
            *) break ;;
        esac
    done
    SEL_REST=("$@")
}

# Reject a selector flag that appears AFTER the leading position (i.e. left in
# SEL_REST), so `dfly-vm down --force --all` fails loudly instead of silently
# ignoring the misplaced `--all`. Not applied to `ssh`, whose trailing args are a
# remote command where -n/--all are legitimate (e.g. `dfly-vm ssh uname -n`).
_reject_late_selectors() {
    local a
    for a in "$@"; do
        case "$a" in
            -n|--vm|--all)
                echo "error: selector flag '${a}' must come before the command's arguments." >&2
                echo "       put it first, e.g. 'dfly-vm up --vm web' (not 'up ... --vm web')." >&2
                return 1 ;;
        esac
    done
    return 0
}

# Resolve which instance(s) a command should act on into the TARGETS array,
# applying the selector and per-command policy. With no selector: a lone VM is
# implied; multiple VMs require --vm/--all, except read-only `cmd_status` which
# defaults to listing them all.
declare -ga TARGETS
_resolve_targets() {
    local fn="$1" n
    local -a all=()
    while IFS= read -r n; do all+=("$n"); done < <(project_instances)
    TARGETS=()

    if [ "$ALL_VMS" = "1" ]; then
        if [ "$fn" = "cmd_ssh" ]; then
            echo "error: --all is not valid for ssh (it opens an interactive session)" >&2
            return 1
        fi
        TARGETS=("${all[@]}")
        return 0
    fi

    if [ -n "$SELECTED_VM" ]; then
        if ! instance_known "$SELECTED_VM"; then
            echo "error: '${PROJECT_NAME}' has no VM named '${SELECTED_VM}'." >&2
            echo "       available: ${all[*]}" >&2
            return 1
        fi
        TARGETS=("$SELECTED_VM")
        return 0
    fi

    if [ "${#all[@]}" -eq 1 ]; then
        TARGETS=("${all[0]}")
        return 0
    fi

    # Multiple VMs, no selector.
    if [ "$fn" = "cmd_status" ]; then
        TARGETS=("${all[@]}")
        return 0
    fi
    echo "error: '${PROJECT_NAME}' declares multiple VMs: ${all[*]}" >&2
    echo "       pick one with --vm NAME, or act on all with --all." >&2
    return 1
}

# Load the project config, resolve targets, and run a per-VM command once per
# selected instance (rebuilding the effective CFG_* via _select_vm each time).
# Returns nonzero if any instance fails.
run_project_cmd() {
    local fn="$1"; shift
    load_project_config || return 1
    _parse_selector "$@" || return 1
    # `ssh` forwards its trailing args to the guest, so -n/--all there are the
    # remote command's, not ours; every other command rejects a misplaced selector.
    if [ "$fn" != "cmd_ssh" ]; then
        _reject_late_selectors "${SEL_REST[@]}" || return 1
    fi
    _resolve_targets "$fn" || return 1

    local t rc=0 multi=0
    [ "${#TARGETS[@]}" -gt 1 ] && multi=1
    for t in "${TARGETS[@]}"; do
        _select_vm "$t"
        [ "$multi" -eq 1 ] && echo "=== ${VM_LABEL} ==="
        "$fn" "${SEL_REST[@]}" || rc=1
    done
    return "$rc"
}

# --- commands --------------------------------------------------------------

# Remove the partial clone recorded in DFLY_UP_PARTIAL (armed by cmd_up around
# the fragile fresh-clone + key-install window). Fires from the INT/TERM/EXIT
# trap so a Ctrl-C or a set -e abort mid-clone leaves no half-built VM behind.
# The shared per-project SSH key lives one level up (PROJECT_VMS_DIR), so it is
# never touched. Cleared once disarmed, so it is a no-op on a clean exit.
DFLY_UP_PARTIAL=""
_cmd_up_abort_cleanup() {
    [ -n "${DFLY_UP_PARTIAL:-}" ] || return 0
    echo "aborting: removing partial clone ${DFLY_UP_PARTIAL}" >&2
    rm -rf "$DFLY_UP_PARTIAL"
    DFLY_UP_PARTIAL=""
}
_cmd_up_disarm() { DFLY_UP_PARTIAL=""; trap - EXIT INT TERM; }

cmd_up() {
    local base FORWARD_HOSTFWD
    DFLY_UP_PARTIAL=""
    base="$(dfly_base_image_path "$CFG_image_version")"

    _load_runtime

    if _is_running; then
        echo "VM '${VM_LABEL}' already running (pid $(cat "$VM_PID_FILE"), ssh port ${SSH_PORT:-?})"
        return 0
    fi

    # Expand project port forwards once, up front: a malformed forward_ports entry
    # should fail here, not 8× deep in the boot bind-retry loop. FORWARD_HOSTFWD is
    # passed to _boot_with_free_port on both the initial and post-provision boots.
    if ! FORWARD_HOSTFWD="$(_forward_hostfwd_args)"; then
        return 1
    fi
    # Catch a host-port collision now (with the port named) rather than as a
    # misleading SSH-bind failure after cloning — see _check_forward_ports_free.
    _check_forward_ports_free || return 1

    # Validate the base/version before touching anything.
    if [ -f "$VM_DISK" ]; then
        # Existing clone: it must match the configured version, and the base it
        # was built from must still exist (its overlay references it absolutely).
        if [ -n "${IMAGE_VERSION:-}" ] && [ "${IMAGE_VERSION}" != "$CFG_image_version" ]; then
            echo "error: clone '${VM_LABEL}' was built from image_version ${IMAGE_VERSION}," >&2
            echo "       but .dfly-vm.toml now requests ${CFG_image_version}." >&2
            echo "       run 'dfly-vm destroy' to rebuild this project from ${CFG_image_version}." >&2
            return 1
        fi
        local clone_base="${BASE_IMAGE:-$base}"
        if [ ! -f "$clone_base" ]; then
            echo "error: the base image this clone was built from is gone:" >&2
            echo "       ${clone_base}" >&2
            echo "       this clone is unusable without it — run 'dfly-vm destroy', then" >&2
            echo "       'dfly-vm build-base --version ${CFG_image_version}'." >&2
            return 1
        fi
    elif [ ! -f "$base" ]; then
        echo "error: base image not found: ${base}" >&2
        echo "run: dfly-vm build-base --version ${CFG_image_version}" >&2
        return 1
    fi

    mkdir -p "$VM_HOME"

    # Persistent state recorded into runtime.env (see _write_runtime). KEYED is
    # preserved across loads so we don't re-inject the key into an existing clone.
    IMAGE_VERSION="$CFG_image_version"
    BASE_IMAGE="$base"
    KEYED="${KEYED:-0}"

    if [ ! -f "$VM_SSH_KEY" ]; then
        echo "Generating per-project SSH key..."
        ssh-keygen -t ed25519 -f "$VM_SSH_KEY" -N '' -C "dfly-vm-${PROJECT_NAME}" >/dev/null
    fi

    local fresh=0
    if [ ! -f "$VM_DISK" ]; then
        fresh=1
        # Arm cleanup: from here until the key is installed, an interrupt or an
        # error must not leave a half-built clone that a later `up` would mistake
        # for a usable one. VM_HOME is this VM's dir only (the shared key is safe).
        DFLY_UP_PARTIAL="$VM_HOME"
        trap '_cmd_up_abort_cleanup' EXIT
        trap '_cmd_up_abort_cleanup; exit 130' INT TERM
        echo "COW-cloning base image -> ${VM_DISK}"
        qemu-img create -f qcow2 -F qcow2 -b "$base" "$VM_DISK" >/dev/null
        qemu-img create -f qcow2 "$VM_SWAP" "$CFG_swap_size" >/dev/null
    fi

    # Inject the per-project SSH key on first boot. Keyed-ness is tracked
    # independently of disk presence, and a failed key-install boot removes the
    # partial clone so a later `up` retries cleanly (rather than booting a clone
    # that can never be reached over SSH).
    if [ "$fresh" -eq 1 ] || [ "${KEYED}" != "1" ]; then
        echo "First boot: injecting SSH key via PFI..."
        local key_iso="${VM_HOME}/keyinstall.iso"
        _make_keyinstall_iso "$key_iso"
        if ! _boot_keyinstall "$key_iso"; then
            echo "error: key-install boot failed; removing partial clone so 'dfly-vm up' can retry cleanly" >&2
            if [ "$fresh" -eq 1 ]; then
                _cmd_up_abort_cleanup      # remove the whole fresh clone dir
            else
                rm -f "$key_iso" "$VM_DISK" "$VM_SWAP"
            fi
            _cmd_up_disarm
            return 1
        fi
        rm -f "$key_iso"
        KEYED=1
    fi
    # Past the fragile clone + key-install window: the clone is bootable and
    # keyed, so stop treating it as disposable (a later interrupt leaves it for
    # inspection rather than deleting it).
    _cmd_up_disarm

    echo "Booting VM '${VM_LABEL}' (mem=${CFG_memory} cpus=${CFG_cpus})..."
    if ! _boot_with_free_port "$FORWARD_HOSTFWD"; then
        echo "error: VM failed to start (could not bind a free SSH port)" >&2
        return 1
    fi
    local port="$BOOT_PORT"

    echo "Waiting for SSH (port ${port})..."
    if ! _wait_for_ssh "$port"; then
        echo "error: VM did not become reachable over SSH on port ${port}" >&2
        return 1
    fi

    # Provision once per clone, then snapshot the provisioned state for `restore`.
    if [ "${PROVISIONED:-0}" != "1" ]; then
        local hook="${PROJECT_DIR}/${CFG_provision}"
        if [ -f "$hook" ]; then
            echo "Running provision hook: ${CFG_provision}"
            # shellcheck disable=SC2046
            if ! ssh $(dfly_ssh_opts_batch "$port") root@localhost '/usr/local/bin/bash -s' < "$hook"; then
                echo "error: provision hook failed" >&2
                return 1
            fi
        else
            echo "note: no provision hook at ${hook}; skipping"
        fi

        echo "Snapshotting provisioned state..."
        _stop_vm
        cp "$VM_DISK" "$(_provisioned_image)"
        PROVISIONED=1

        echo "Re-booting VM for use..."
        if ! _boot_with_free_port "$FORWARD_HOSTFWD"; then
            echo "error: VM failed to restart after provisioning" >&2
            return 1
        fi
        port="$BOOT_PORT"
        if ! _wait_for_ssh "$port"; then
            echo "error: VM did not come back after provisioning" >&2
            return 1
        fi
    fi

    echo "✓ VM '${VM_LABEL}' is up (ssh port ${port}). Try: dfly-vm ssh 'uname -a'"
}

cmd_ssh() {
    _load_runtime
    if [ -z "${SSH_PORT:-}" ] || ! _is_running; then
        echo "error: VM '${VM_LABEL}' is not running. Run: dfly-vm up" >&2
        return 1
    fi
    # shellcheck disable=SC2046
    exec ssh $(dfly_ssh_opts "$SSH_PORT") root@localhost "$@"
}

cmd_sync() {
    _load_runtime
    if [ -z "${SSH_PORT:-}" ] || ! _is_running; then
        echo "error: VM '${VM_LABEL}' is not running. Run: dfly-vm up" >&2
        return 1
    fi
    if [ -z "${CFG_sync_path:-}" ]; then
        echo "error: sync_path not set in .dfly-vm.toml" >&2
        return 1
    fi
    # shellcheck disable=SC2046
    ssh $(dfly_ssh_opts_batch "$SSH_PORT") root@localhost "mkdir -p '${CFG_sync_path}'"

    # Always exclude VCS/tooling dirs; append any comma-separated patterns from
    # the project's `exclude = "..."` config key.
    local -a excludes=(--exclude='.git' --exclude='.dfly-vm')
    if [ -n "${CFG_exclude:-}" ]; then
        local IFS=',' e
        for e in $CFG_exclude; do
            e="${e#"${e%%[![:space:]]*}"}"   # ltrim
            e="${e%"${e##*[![:space:]]}"}"    # rtrim
            [ -n "$e" ] && excludes+=(--exclude="$e")
        done
    fi

    echo "Syncing ${PROJECT_DIR}/ -> ${CFG_sync_path}/ ..."
    # shellcheck disable=SC2046
    rsync -az --delete \
        "${excludes[@]}" \
        -e "ssh $(dfly_ssh_opts_batch "$SSH_PORT")" \
        "${PROJECT_DIR}/" "root@localhost:${CFG_sync_path}/"
    echo "✓ synced"
}

cmd_test() {
    local name="${1:-}"
    if [ -z "$name" ]; then
        echo "available tests (from [tests] in .dfly-vm.toml):"
        for k in "${!DFLY_TESTS[@]}"; do printf "  %-16s %s\n" "$k" "${DFLY_TESTS[$k]}"; done
        return 0
    fi
    if [ -z "${DFLY_TESTS[$name]+x}" ]; then
        echo "error: no test named '$name' in [tests]" >&2
        return 1
    fi
    if [ -z "${CFG_sync_path:-}" ]; then
        echo "error: sync_path not set in .dfly-vm.toml (needed to run tests)" >&2
        return 1
    fi
    cmd_sync || return 1
    _load_runtime
    echo "Running test '${name}': ${DFLY_TESTS[$name]}"
    # The base image's default root shell is csh; run the (POSIX/bash) test
    # command under bash, fed via stdin to avoid remote-shell quoting pitfalls.
    # shellcheck disable=SC2046
    { printf 'cd %q || exit 1\n' "$CFG_sync_path"; printf '%s\n' "${DFLY_TESTS[$name]}"; } \
        | ssh $(dfly_ssh_opts_batch "$SSH_PORT") root@localhost '/usr/local/bin/bash -s'
}

cmd_status() {
    _load_runtime
    if _is_running; then
        echo "VM '${VM_LABEL}': RUNNING (pid $(cat "$VM_PID_FILE"), ssh port ${SSH_PORT:-?})"
        echo "  ssh: dfly-vm ssh"
    else
        echo "VM '${VM_LABEL}': stopped"
    fi
    if [ -f "$VM_DISK" ]; then
        echo "  disk: ${VM_DISK} (provisioned=${PROVISIONED:-0})"
    else
        echo "  disk: none (run: dfly-vm up)"
    fi
}

cmd_restore() {
    local snap
    snap="$(_provisioned_image)"
    if [ ! -f "$snap" ]; then
        echo "error: no provisioned snapshot for '${VM_LABEL}': ${snap}" >&2
        echo "       run 'dfly-vm up' first (it snapshots after provisioning)." >&2
        return 1
    fi
    _load_runtime
    if [ -n "${BASE_IMAGE:-}" ] && [ ! -f "$BASE_IMAGE" ]; then
        echo "error: the base image this snapshot depends on is gone: ${BASE_IMAGE}" >&2
        echo "       restoring would produce an unbootable clone — run 'dfly-vm destroy' and rebuild." >&2
        return 1
    fi
    echo "Stopping VM..."
    _stop_vm 1   # discarding the live disk anyway; no need to flush the guest
    echo "Restoring '${VM_LABEL}' to provisioned state (COW reset)..."
    rm -f "$VM_DISK" "$VM_SWAP"
    if ! qemu-img create -f qcow2 -F qcow2 -b "$snap" "$VM_DISK" >/dev/null; then
        echo "error: failed to restore from snapshot" >&2
        return 1
    fi
    echo "✓ restored. Run 'dfly-vm up' to boot."
}

cmd_down() {
    local force=0
    case "${1:-}" in
        -f|--force) force=1 ;;
    esac
    if ! _is_running; then
        echo "VM '${VM_LABEL}': already stopped"
        rm -f "$VM_PID_FILE"
        return 0
    fi
    if [ "$force" = "1" ]; then
        echo "Stopping VM '${VM_LABEL}' (forced)..."
    else
        echo "Stopping VM '${VM_LABEL}'..."
    fi
    _stop_vm "$force"
    echo "✓ stopped"
}

cmd_destroy() {
    _stop_vm 1   # about to delete the clone; skip the graceful poweroff
    if [ ! -d "$VM_HOME" ]; then
        echo "VM '${VM_LABEL}': nothing to destroy"
        return 0
    fi
    # Safety: only ever remove this project's VM dir, never the shared base.
    echo "Destroying VM clone: ${VM_HOME}"
    rm -rf "$VM_HOME"
    echo "✓ destroyed (shared base image untouched)"
}

# Print one instance line: "    <name>   running|stopped (port, provisioned=N)".
_list_instance() {
    local dir="$1" name running="stopped" port="" prov="" pid
    name="$(basename "$dir")"
    if [ -f "${dir}/vm.pid" ] && kill -0 "$(cat "${dir}/vm.pid" 2>/dev/null)" 2>/dev/null; then
        running="running"
    fi
    if [ -f "${dir}/runtime.env" ]; then
        # shellcheck disable=SC1090,SC1091
        port="$(. "${dir}/runtime.env"; echo "${SSH_PORT:-}")"
        # shellcheck disable=SC1090,SC1091
        prov="$(. "${dir}/runtime.env"; echo "${PROVISIONED:-0}")"
    fi
    printf "    %-16s %-8s" "$name" "$running"
    [ -n "$port" ] && printf " ssh-port=%s" "$port"
    [ -n "$prov" ] && printf " provisioned=%s" "$prov"
    printf "\n"
}

cmd_list() {
    echo "Base images (${DFLY_IMAGES_DIR}):"
    if [ -d "$DFLY_IMAGES_DIR" ] && [ -n "$(ls -A "$DFLY_IMAGES_DIR" 2>/dev/null)" ]; then
        ls -1 "$DFLY_IMAGES_DIR" 2>/dev/null | sed 's/^/  /'
    else
        echo "  (none — run: dfly-vm build-base)"
    fi
    echo "Project VMs (${DFLY_VMS_DIR}):"
    if [ ! -d "$DFLY_VMS_DIR" ] || [ -z "$(ls -A "$DFLY_VMS_DIR" 2>/dev/null)" ]; then
        echo "  (none)"
        return 0
    fi
    local proj inst had_inst
    for proj in "$DFLY_VMS_DIR"/*/; do
        [ -d "$proj" ] || continue
        echo "  $(basename "$proj")"
        if [ -f "${proj}disk.qcow2" ]; then
            # Pre-migration flat layout (migrated on next per-project command).
            echo "    (unmigrated single-VM layout — run any dfly-vm command here)"
            continue
        fi
        had_inst=0
        for inst in "$proj"*/; do
            [ -d "$inst" ] || continue
            had_inst=1
            _list_instance "$inst"
        done
        [ "$had_inst" -eq 0 ] && echo "    (no VM clones)"
    done
}
