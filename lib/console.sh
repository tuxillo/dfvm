#!/usr/bin/env bash
# dfvm — the serial console of a VM.
#
# The base image has its console on the serial port, so this covers the boot loader, the
# kernel's messages, a panic, and the kernel debugger. QEMU connects it to files in
# VM_HOME: everything the guest printed since QEMU started is in console.log, and what
# is written to the named pipe console.in is typed on the console. monitor.in is the same
# for QEMU's own monitor. Pipes, not sockets: those take one connection at a time, and
# need a tool to connect with.

# Create the files, and set VM_CONSOLE_ARGS to the options that make QEMU use them.
_console_prepare() {
    local c
    rm -f "${VM_HOME}/console.log"
    for c in "${VM_HOME}/console" "${VM_HOME}/monitor"; do
        rm -f "${c}.in" "${c}.out"
        # QEMU wants an output too. The console's is in the log already.
        mkfifo "${c}.in" && ln -s /dev/null "${c}.out" || return 1
    done
    VM_CONSOLE_ARGS=(
        -chardev "pipe,id=console,path=${VM_HOME}/console,logfile=${VM_HOME}/console.log"
        -serial chardev:console
        -monitor "pipe:${VM_HOME}/monitor"
    )
}

# The last line on the console, complete or not. The kernel debugger's prompt is "db> ".
_console_last() { tail -c 200 "${VM_HOME}/console.log" | tr -d '\r\000' | tail -n 1; }

# Write $2 to the pipe $1 (console.in or monitor.in), and print what the guest says until
# it has been quiet for a second, or for a minute at most. The kernel debugger stops after
# every screen of a long answer; a space gets the next one.
_console_ask() {
    local log="${VM_HOME}/console.log" end=$((SECONDS + 60)) quiet=0 start size now
    start=$(wc -c < "$log"); size=$start
    printf '%s' "$2" 1<>"${VM_HOME}/$1"      # <> doesn't wait for a reader
    while [ "$quiet" -lt 5 ] && [ "$SECONDS" -lt "$end" ]; do
        [ "$(_console_last)" != "--More--" ] || printf ' ' 1<>"${VM_HOME}/console.in"
        sleep 0.2
        now=$(wc -c < "$log")
        if [ "$now" -eq "$size" ]; then quiet=$((quiet + 1)); else quiet=0; size=$now; fi
    done
    tail -c +$((start + 1)) "$log" | tr -d '\r\000' | sed 's/^--More--//'
}

# Print what the kernel said if it panicked since QEMU started, or entered the debugger.
# Fails if it did neither. The message can follow something else on its line, such as the
# login prompt. savecore repeats the one of an earlier panic: "reboot after panic: ...".
_console_panic() {
    tr -d '\r\000' < "${VM_HOME}/console.log" | grep -a -v ' after panic: ' |
        grep -a -o -E '(panic: |Fatal (trap|user|double) |^Stopped at |^db> ).*' | sed -n 1p | grep .
}

# Connect the terminal to the console until Ctrl-C, or until the VM stops. In a subshell,
# so that Ctrl-C ends this and nothing else, and the terminal is always restored.
_console_attach() (
    saved="$(stty -g)" || exit 1
    echo "Console of VM '${VM_LABEL}'. Ctrl-C leaves it, the VM keeps running."
    tail -n 20 -f "${VM_HOME}/console.log" & log=$!
    trap 'stty "$saved"; echo; kill "$log"' EXIT
    trap 'exit 0' INT TERM HUP
    stty -icanon -echo        # keys as they are typed; the guest echoes them
    while :; do
        rc=0; IFS= read -r -N 1 -t 2 key || rc=$?
        if [ "$rc" -eq 0 ]; then
            [ "$key" != $'\n' ] || key=$'\r'      # Enter
            printf '%s' "$key" 1<>"${VM_HOME}/console.in"
        elif [ "$rc" -le 128 ] || ! _is_running; then     # more than 128: nothing typed
            break
        fi
    done
)

# dfvm console [--log | --break | COMMAND...]
cmd_console() {
    if [ "$*" = "--log" ]; then
        cat "${VM_HOME}/console.log"
        return
    fi
    _require_running || return 1
    if [ "$*" = "--break" ]; then
        # An NMI gets through to a kernel that hangs. In the debugger already, it would wait
        # and enter it again after `continue`.
        if [ "$(_console_last)" = "db> " ]; then echo "in the kernel debugger already"
        else _console_ask monitor.in $'nmi\n'; fi
    elif [[ "${1:-}" == -* ]]; then
        echo "error: unknown option '$*' for 'console' (see: dfvm help)" >&2
        return 1
    elif [ "$#" -gt 0 ]; then
        _console_ask console.in "$*"$'\r'
    elif [ -t 0 ]; then
        _console_attach
    else
        echo "error: 'dfvm console' needs a terminal, or a command to type" >&2
        return 1
    fi
}
