#!/usr/bin/env bash
# dfvm — run a test in a clean VM, with a kernel of our own, as often as asked, and say
# how each run ended:
#
#   PASS     the command returned 0
#   FAIL     it returned something else
#   PANIC    the kernel panicked, or entered the debugger by itself
#   REBOOT   the VM started again, without a panic
#   GONE     its QEMU ended
#   TIMEOUT  the time is up, but the VM still answers
#   HANG     the time is up, and it doesn't
#
# The runs have a VM of their own in VM_HOME/run, so the one of `dfvm up` stays as it is.
# Its disks are overlays; kernel.qcow2 is made once per kernel, disk.qcow2 for every run:
#
#   provisioned.qcow2 (from `up`)  <-  kernel.qcow2 (kernel installed)  <-  disk.qcow2

# What to ask the kernel debugger after a panic or a hang.
DFVM_DDB_COMMANDS=("trace" "show registers" "ps" "show lockedvnodes" "show tokens")

# Select the VM for the runs of the selected VM.
_select_run_vm() {
    _set_project_paths "$PROJECT_NAME" "${VM_NAME}/run"
    CFG_ssh_port=""        # the VM of `up` may hold it
}

# Start the run VM on a new overlay on image $1.
_start_run_vm() {
    _stop_vm 1 || return 1
    rm -f "$VM_DISK" "$VM_SWAP"
    qemu-img create -f qcow2 -F qcow2 -b "$1" "$VM_DISK" >/dev/null || return 1
    PROVISIONED=1; KEYED=1; IMAGE_VERSION="$CFG_image_version"; BASE_IMAGE="$1"
    _boot_with_free_port ""
}

# Install the kernel in directory $1 on top of RUN_BASE, unless that was done before, and
# make RUN_BASE the result.
_prepare_kernel() {
    local layer="${VM_HOME}/kernel.qcow2" id
    _collect_kernel "$1" || return 1
    id="$(cat "${VM_HOME}"/kernel/* "$RUN_BASE" | cksum)" || return 1
    if [ "$id" != "$(cat "${layer}.id" 2>/dev/null)" ]; then
        rm -f "${layer}.id"
        _start_run_vm "$RUN_BASE" && _wait_for_ssh "$BOOT_PORT" && _install_kernel && _stop_vm || return 1
        mv "$VM_DISK" "$layer" && echo "$id" > "${layer}.id" || return 1
    fi
    RUN_BASE="$layer"
}

# Does the guest answer? A guest that hangs can still accept the connection, and ssh's own
# limits don't cover the login.
_guest_answers() {
    timeout 20 ssh "${SSH_OPTS[@]}" root@localhost true >/dev/null 2>&1 </dev/null
}

# Print what became of the VM, if it isn't what it was. Fails if it is.
_vm_fate() {
    if _console_panic >/dev/null; then echo PANIC
    elif [ "$(grep -a -c "Escape to loader prompt" "${VM_HOME}/console.log")" -gt 1 ]; then echo REBOOT
    elif ! _is_running; then echo GONE
    else return 1; fi
}

# Run the command in the guest, with its output in file $1, and set RESULT.
_run_and_watch() {
    local start=$SECONDS pid rc=0 detail=""
    # 9>&-: should dfvm be killed, this must not keep its lock.
    printf 'cd %q || exit 1\n%s\n' "${CFG_sync_path:-/root}" "$cmd" |
        ssh "${SSH_OPTS[@]}" root@localhost '/usr/local/bin/bash -s' > "$1" 2>&1 9>&- &
    pid=$!
    until RESULT="$(_vm_fate)"; do
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" || rc=$?
            pid=""
            # 255 can also mean that the connection broke. If the VM doesn't answer
            # either, keep watching it.
            if [ "$rc" -ne 255 ] || _guest_answers; then
                sleep 1        # a panic can follow right after the command's end
                if RESULT="$(_vm_fate)"; then break; fi
                if [ "$rc" -eq 0 ]; then RESULT=PASS; else RESULT=FAIL; detail=" (exit status ${rc})"; fi
                break
            fi
        elif [ $((SECONDS - start)) -ge "$limit" ]; then
            if _guest_answers; then RESULT=TIMEOUT; else RESULT=HANG; fi
            break
        fi
        sleep 0.5
    done
    [ -z "$pid" ] || { kill "$pid"; wait "$pid"; } 2>/dev/null
    RESULT+=" after $((SECONDS - start)) s${detail}"
}

# Do run number $1 and set RESULT. Its output and console go to $2/run-$1.*.
_run_once() {
    local out="${2}/run-${1}.out" c
    _start_run_vm "$RUN_BASE" || return 1
    if { _wait_for_ssh "$BOOT_PORT" && VERSION="$(_running_kernel "$name")" &&
         { [ -z "${CFG_sync_path:-}" ] || cmd_sync; }; } > "$out" 2>&1; then
        _run_and_watch "$out"
    else
        # Is that the VM's fault, or something else's?
        if ! RESULT="$(_vm_fate)"; then
            if _guest_answers; then cat "$out" >&2; return 1; fi
            RESULT=HANG
        fi
        RESULT+=" before the test"
    fi
    case "$RESULT" in
        HANG*|TIMEOUT*) _console_ask monitor.in $'nmi\n' >/dev/null ;;
        PANIC*) _console_ask console.in "" >/dev/null; RESULT+=" ($(_console_panic))" ;;
    esac
    for c in "${DFVM_DDB_COMMANDS[@]}"; do
        # Not in the debugger: all is well, or it is dumping, or broken for good.
        [ "$(_console_last)" = "db> " ] || break
        _console_ask console.in "${c}"$'\r' >/dev/null
    done
    cp "${VM_HOME}/console.log" "${2}/run-${1}.console"
}

# The runs of cmd_run, whose variables this uses.
_run_all() {
    local RESULT VERSION="" results summary i
    local -A count=()
    [ -z "$kernel" ] || _prepare_kernel "$kernel" || return 1
    results="${PROJECT_DIR}/.dfvm/results/$(date +%Y%m%d-%H%M%S)"
    summary="${results}/summary.txt"
    mkdir -p "$results" && echo '*' > "${results%/*}/.gitignore" || return 1
    printf 'vm: %s\nkernel: %s\ncommand: %s\n' "$VM_LABEL" "${kernel:-stock}" "$cmd" | tee "$summary"
    for ((i = 1; i <= times; i++)); do
        _run_once "$i" "$results" || return 1
        echo "run ${i}: ${RESULT}" | tee -a "$summary"
        RESULT="${RESULT%% *}"; count[$RESULT]=$((${count[$RESULT]:-0} + 1))
    done
    { echo "version: ${VERSION}"
      for i in "${!count[@]}"; do echo "total: ${count[$i]} of ${times} ${i}"; done
    } | tee -a "$summary"
    echo "saved in ${results}"
    [ "${count[PASS]:-0}" -eq "$times" ]
}

# dfvm run [--kernel DIR] [--times N] [--timeout SECONDS] TEST | -- COMMAND...
cmd_run() {
    local kernel="" name="*" times=1 limit=600 cmd="" rc=0 RUN_BASE
    while [ "$#" -gt 1 ]; do
        case "$1" in
            --kernel)  kernel="${2:-/nonexistent}"; name="$DFVM_KERNEL_NAME" ;;
            --times)   times="$2" ;;
            --timeout) limit="$2" ;;
            *) break ;;
        esac
        shift 2
    done
    if [ "${1:-}" = "--" ]; then shift; cmd="$*"
    elif [ "$#" -eq 1 ]; then cmd="${DFVM_TESTS[$1]:-}"; fi
    if [ -z "$cmd" ] || ! [[ "$times" =~ ^[1-9][0-9]*$ && "$limit" =~ ^[1-9][0-9]*$ ]]; then
        echo "usage: dfvm run [--kernel DIR] [--times N] [--timeout SECONDS] TEST | -- COMMAND..." >&2
        echo "       TEST is one of [tests] in .dfvm.toml: ${!DFVM_TESTS[*]}" >&2
        return 1
    fi
    RUN_BASE="$(_provisioned_image)"
    if [ ! -f "$RUN_BASE" ]; then
        echo "error: no provisioned snapshot for '${VM_LABEL}'; run 'dfvm up' first" >&2
        return 1
    fi
    _select_run_vm
    mkdir -p "$VM_HOME" && exec 9>"${VM_HOME}/lock" || return 1
    if ! flock -n 9; then
        echo "error: another 'dfvm run' is already in progress for '${VM_LABEL}'." >&2
        return 1
    fi
    # Nothing in this VM is worth keeping, so leave none behind, however we end. With --all
    # there is a next VM: the trap must be gone before that is selected.
    trap '_stop_vm 1' EXIT
    trap 'exit 130' INT TERM HUP
    _run_all || rc=1
    _stop_vm 1 || rc=1
    trap - EXIT INT TERM HUP
    return "$rc"
}
