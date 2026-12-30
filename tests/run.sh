#!/usr/bin/env bash
# Regression tests for dfvm. No VM is booted: qemu-system, ssh, rsync and curl are
# stubs (tests/stubs), all state lives in a temp dir. qemu-img, genisoimage,
# ssh-keygen and flock are the real tools.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
REAL_PATH="$PATH"
# shellcheck source=lib/host.sh
source "${ROOT}/lib/host.sh"
ACCEL_DEV="/dev/$(dfvm_host_accel)"
export PATH="${ROOT}/tests/stubs:${PATH}"
unset "${!DFVM_@}" "${!DFLY_@}" 2>/dev/null || true
PASS=0; FAIL=0; SKIP=0; BG=()

cleanup() {
    local p
    # Only stub VMs and helpers started by this run.
    for p in $(find "$TMP" -name vm.pid -exec cat {} + 2>/dev/null) "${BG[@]}"; do
        kill "$p" 2>/dev/null
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

for c in qemu-img genisoimage ssh-keygen flock; do
    command -v "$c" >/dev/null || { echo "tests need $c" >&2; exit 2; }
done

# --- harness ---------------------------------------------------------------
new() {   # new NAME [DATA_DIR_NAME]: fresh data dir and project dir for one scenario
    T="${TMP}/$1"; P="${T}/proj"
    export DFVM_DATA_DIR="${T}/${2:-data}" STUB_LOG="${T}/log"
    mkdir -p "$P/.dfvm" "${DFVM_DATA_DIR}/images"; : > "$STUB_LOG"
    BASE="${DFVM_DATA_DIR}/images/dfly-6.4.2-base.qcow2"
    qemu-img create -q -f qcow2 "$BASE" 1M
    VM="${DFVM_DATA_DIR}/vms/proj/default"
    echo 'echo hook' > "$P/.dfvm/provision.sh"
    printf 'image_version = "6.4.2"\nsync_path = "/root/p"\n[tests]\nunit = "go test"\n' > "$P/.dfvm.toml"
}
run() { OUT="$(cd "$P" && "${ROOT}/bin/dfvm" "$@" 2>&1 </dev/null)"; RC=$?; }
check() {   # check DESCRIPTION COMMAND...
    local d="$1"; shift
    if "$@"; then PASS=$((PASS + 1)); echo "ok   - $d"
    else FAIL=$((FAIL + 1)); echo "FAIL - $d (rc=${RC:-}, output:)"; sed 's/^/       /' <<<"${OUT:-}"; fi
}
ok()     { [ "$RC" -eq 0 ]; }
fails()  { [ "$RC" -ne 0 ]; }
says()   { [[ "$OUT" == *"$1"* ]]; }
silent() { [[ "$OUT" != *"$1"* ]]; }
logged() { grep -qF -- "$1" "$STUB_LOG"; }
unlogged() { ! logged "$1"; }
exists() { [ -e "$1" ]; }
gone()   { [ ! -e "$1" ]; }
alive()  { kill -0 "$1" 2>/dev/null; }
eq()     { [ "$1" = "$2" ] || { echo "       got <$1>, want <$2>"; false; }; }

tty_run() {   # tty_run INPUT COMMAND: run it on a terminal of its own, typing INPUT after 2 seconds
    local in="$1" cmd="$2"
    if script --version 2>/dev/null | grep -q util-linux
    then { sleep 2; printf '%b' "$in"; sleep 2; } | script -qec "$cmd" /dev/null
    else { sleep 2; printf '%b' "$in"; sleep 2; } | script -q /dev/null /bin/sh -c "$cmd"
    fi 2>&1 | tr -d '\r'
}

# --- lifecycle -------------------------------------------------------------
new basic
run up;               check "up clones, provisions and boots" ok
check "up ran the hook" logged "stdin: echo hook"
check "up took the snapshot" exists "$VM/provisioned.qcow2"
run up;               check "second up is a no-op, and QEMU did not keep the lock" says "already running"
run status;           check "status sees the VM" says "RUNNING"
run list;             check "list sees the VM" says "running"
run test unit;        check "test passes" ok
check "test ran the command" logged "stdin: go test"
check "SSH is forwarded on loopback only" logged "hostfwd=tcp:127.0.0.1:"
check "...and nowhere else" unlogged "hostfwd=tcp::"
run restore;          check "restore works" ok
run up;               check "up after restore" ok
run down;             check "down works" ok
run status;           check "status sees it stopped" says "stopped"

# Both hosts, whichever one this is: only uname tells them apart
for h in Linux:kvm DragonFly:nvmm; do
    new "host${h%:*}"
    mkdir "$T/bin"; printf '#!/bin/sh\necho %s\n' "${h%:*}" > "$T/bin/uname"; chmod +x "$T/bin/uname"
    PATH="$T/bin:$PATH" run up; check "${h%:*}: up works" ok
    check "...every boot uses ${h#*:}" eq "$(grep -c '^qemu ' "$STUB_LOG")" "$(grep -c "^qemu .*-machine accel=${h#*:} " "$STUB_LOG")"
    : > "$T/disk"; : > "$T/iso"
    PATH="$T/bin:$PATH" VM_DISK="$T/disk" VM_IMAGE="$T/iso" VM_DISK_SIZE=1M STUB_CONSOLE="DONE WITH PHASE 1.\n" \
        "${ROOT}/lib/installer/run-phase.sh" 1 "$T/iso" >/dev/null 2>&1 </dev/null
    check "...and so does the installer" eq "$(grep '^qemu ' "$STUB_LOG" | tail -n1 | grep -c "accel=${h#*:} ")" 1
    # A PATH with nothing but what build-base needs to get to its checks
    mkdir "$T/few"; for c in bash dirname readlink mkdir ls find sort grep sed head; do ln -s "$(PATH="$REAL_PATH" command -v $c)" "$T/few/$c"; done
    ln -s "$T/bin/uname" "$T/few/uname"; ln -s "${ROOT}/tests/stubs/curl" "$T/few/curl"
    rm "$BASE"; PATH="$T/few" run build-base; check "...missing tools are named" says "required tool not found: md5sum or md5"
    check "...with this system's advice" says "${h#*:}"
done

# The command line of a VM is long, and the data directory may be reached by another path
new otherpath
run up; ln -s "$DFVM_DATA_DIR" "$T/link"
DFVM_DATA_DIR="$T/link" run status; check "a VM is recognized through a symlink" says "RUNNING"
echo $$ > "$VM/vm.pid.other"; mv "$VM/vm.pid" "$VM/vm.pid.real"; mv "$VM/vm.pid.other" "$VM/vm.pid"
run status;           check "another process with the PID in the file is not the VM" says "stopped"
mv "$VM/vm.pid.real" "$VM/vm.pid"
run destroy --yes

# --- console ---------------------------------------------------------------
new console
run up
run console trace;    check "console types a command and prints the answer" says $'trace\npanic() at panic+0x1'
run console ps;       check "...all screens of it" says "second screen"
run console --break;  check "console --break enters the debugger" says "Stopped at"
run console --break;  check "...once" says "already"
run console --log;    check "console --log has everything since the start" says "Escape to loader prompt"
( exec 5<>"$VM/console.in"; sleep 5 ) & BG+=($!)
run console trace;    check "a console in use elsewhere still takes a command" says "panic() at"
for c in "console --brake" "console --log x" "console --break x" "console --all"; do
    # shellcheck disable=SC2086
    run $c;           check "'$c' is an error" fails
done
run console;          check "the console needs a terminal" says "needs a terminal"
if command -v script >/dev/null; then
    OUT="$(cd "$P" && tty_run 'trace\r\003' "trap : INT; stty -a; '${ROOT}/bin/dfvm' console; echo left; stty -a")"
    check "console on a terminal passes on what is typed" says "panic() at panic+0x1"
    check "...until Ctrl-C" says "left"
    check "...which restores the terminal" eq "$(grep -c -E '(^|[ :])-(icanon|echo)( |$)' <<<"$OUT")" 0
    run status;       check "...and leaves the VM running" says "RUNNING"
fi
run down
run console trace;    check "console needs a running VM" says "is not running"
run console --log;    check "...but not for the log" ok

new bootpanic
STUB_SSH_DOWN=1 STUB_BOOT='panic: no root\r\ndb> ' run up
check "a panic during boot ends the wait" fails
check "...with the message" says "panicked while booting: panic: no root"
new savecore
STUB_BOOT='Dec 29 18:00:00 dragonfly savecore: reboot after panic: old\r\nlogin: ' DFVM_BOOT_TIMEOUT=2 STUB_SSH_DOWN=1 run up
check "an earlier panic is not taken for a new one" says "did not answer over SSH"

# --- kernel ----------------------------------------------------------------
mkkernel() { mkdir -p "$1/dev/x"; echo "$2" > "$1/kernel.debug"; echo "$2" > "$1/kernel.stripped"; echo m > "$1/dev/x/x.ko"; echo n > "$1/y.ko"; }
new kernel
mkkernel "$T/a kernel" one
run kernel "$T/a kernel"; check "kernel needs a running VM" says "is not running"
run up; : > "$STUB_LOG"
STUB_BOOTFILE=/boot/kernel.dfvm/kernel run kernel "$T/a kernel"; check "kernel installs one and boots it" ok
check "...with its modules" eq "$(grep '^tar: ./.' "$STUB_LOG" | sort | tr '\n' ' ')" "tar: ./kernel tar: ./x.ko tar: ./y.ko "
check "...for the loader" logged "set default_kernel=kernel.dfvm"
check "...in a VM started again" eq "$(grep -c -e -daemonize "$STUB_LOG")" 1
run kernel "$T/a kernel"; check "a VM that runs another kernel after all is an error" says "is running /boot/kernel/kernel"
STUB_GUEST_RC=1 run kernel "$T/a kernel"; check "a failed installation is an error" says "could not install the kernel"
run kernel --stock;   check "kernel --stock goes back" ok
run kernel "$T";      check "a directory without a kernel is an error" says "no kernel in"
for c in "kernel" "kernel a b"; do
    # shellcheck disable=SC2086
    run $c;           check "'$c' is an error" fails
done

# --- run -------------------------------------------------------------------
new run
printf 'image_version = "6.4.2"\n[tests]\nt = "true"\np = "stub: panic"\n' > "$P/.dfvm.toml"
run run t;            check "run needs a provisioned VM" says "run 'dfvm up' first"
run up; up_pid="$(cat "$VM/vm.pid")"
R="$P/.dfvm/results"; last() { ls -d "$R"/*/ | tail -n1; }
run run t;            check "run: PASS" says "run 1: PASS after"
check "...is a success" ok
check "...and saves the output" exists "$(last)run-1.out"
check "...the console" grep -q "Escape to loader" "$(last)run-1.console"
check "...and the summary" grep -q "total: 1 of 1 PASS" "$(last)summary.txt"
check "...out of the way of git" grep -qx '\*' "$R/.gitignore"
check "...with a disk of its own" logged "run/disk.qcow2"
run run --times 2 -- stub: fail; check "run: FAIL" says "run 2: FAIL after"
check "...with the exit status" says "(exit status 3)"
check "...is a failure" fails
check "...and saves the output" grep -qx output "$(last)run-2.out"
run run p;            check "run: PANIC, with the message" says "s (panic: stubbed)"
check "...and what the debugger says" grep -q "panic() at panic+0x1" "$(last)run-1.console"
check "...to every question" grep -q "show tokens" "$(last)run-1.console"
run run -- stub: fault; check "run: PANIC for a fault without that word" says "(Fatal user address access from kernel mode"
run run -- stub: late; check "run: PANIC right after the command's end" says "PANIC after"
run run -- stub: reboot; check "run: REBOOT" says "REBOOT after"
run run -- stub: gone; check "run: GONE" says "GONE after"
run run -- stub: lost; check "run: a broken connection to a VM that answers" says "(exit status 255)"
run run --timeout 1 -- stub: hang; check "run: HANG" says "HANG after"
check "...and what the debugger says" grep -q "panic() at panic+0x1" "$(last)run-1.console"
run run --timeout 1 -- stub: slow; check "run: TIMEOUT" says "TIMEOUT after"
check "...and what the debugger says" grep -q "panic() at panic+0x1" "$(last)run-1.console"
DFVM_BOOT_TIMEOUT=1 STUB_SSH_DOWN=1 run run --times 2 t; check "a VM that doesn't come up is a result: HANG" says "2 of 2 HANG"
check "...which says when" says "run 1: HANG before the test"
STUB_BOOT='panic: no root\r\ndb> ' STUB_SSH_DOWN=1 run run t; check "...or PANIC" says "PANIC before the test (panic: no root)"
STUB_QEMU_FAIL="no kvm" run run t; check "a QEMU that doesn't start is not a result" silent "run 1:"
check "...but an error" says "qemu: no kvm"
check "the VM of 'up' is still the same" eq "$(cat "$VM/vm.pid")" "$up_pid"
check "...and no other VM is left" gone "$VM/run/vm.pid"
: > "$STUB_LOG"; run run -- ls -h -n --all --help; check "the command keeps its options" logged "stdin: ls -h -n --all --help"
for c in "run" "run nope" "run t x" "run --times 0 t" "run --times" "run --kernel /nonexistent t" "run --tiems 2 t" "run --"; do
    # shellcheck disable=SC2086
    run $c;           check "'$c' is an error" fails
done
mkkernel "$T/k" one; export STUB_BOOTFILE=/boot/kernel.dfvm/kernel; : > "$STUB_LOG"
run run --kernel "$T/k" --times 2 t; check "run --kernel works" says "2 of 2 PASS"
run run --kernel "$T/k" t; check "...and installs a kernel once" eq "$(grep -c '^tar: ./kernel' "$STUB_LOG")" 1
mkkernel "$T/k" two; run run --kernel "$T/k" t; check "...but another one anew" eq "$(grep -c '^tar: ./kernel' "$STUB_LOG")" 2
unset STUB_BOOTFILE
run run --kernel "$T/k" t; check "a VM that runs another kernel is an error" says "is running /boot/kernel/kernel"

: > "$STUB_LOG"
( cd "$P" && exec "${ROOT}/bin/dfvm" run -- stub: slow >"$T/first" 2>&1 </dev/null ) & first=$!
for _ in $(seq 100); do logged "stdin: stub: slow" && break; sleep 0.1; done
run_pid="$(cat "$VM/run/vm.pid")"
run run t;            check "a second run at the same time is refused" says "already in progress"
check "...and leaves the first one's VM alone" alive "$run_pid"
kill "$first"; wait "$first"; check "an interrupted run says so" eq "$?" 130
check "...and stops its VM" eq "$(kill -0 "$run_pid" 2>/dev/null; echo $?)" 1
check "...but not the one of 'up'" alive "$up_pid"
( cd "$P" && exec "${ROOT}/bin/dfvm" run -- stub: slow >"$T/first" 2>&1 </dev/null ) & first=$!
for _ in $(seq 100); do [ -s "$VM/run/vm.pid" ] && break; sleep 0.1; done; run_pid="$(cat "$VM/run/vm.pid")"
pkill -9 -P "$first"; kill -9 "$first"; wait "$first" 2>/dev/null; sleep 1
run destroy --yes;    check "destroy also stops what a killed run left" eq "$(kill -0 "$run_pid" 2>/dev/null; echo "$?$RC")" 10

new runall            # --all: a VM's end must not reach into the next one
printf 'image_version = "6.4.2"\n[tests]\nt = "true"\n[vms.a]\n[vms.b]\n' > "$P/.dfvm.toml"
VMA="${VM%/*}/a"; VMB="${VM%/*}/b"
run up --all; b_pid="$(cat "$VMB/vm.pid")"; rm "$VMB/provisioned.qcow2"
run run --all --kernel /nonexistent t
check "a run that fails for one VM leaves the next one's alone" alive "$b_pid"
run run --vm a t;     check "run works with several VMs" says "1 of 1 PASS"

new nonascii $'d\xc3\xa4ta'
LC_ALL=C run up; LC_ALL=C run status; check "a VM is recognized in a directory that isn't ASCII" says "RUNNING"

# 3: a failing step must fail the command
new syncfail
run up
STUB_RSYNC_RC=23 run test unit
check "test fails when rsync fails" fails
check "failed sync is not reported as synced" silent "✓ synced"
check "test command is not run on stale code" unlogged "stdin: go test"

new snapfail
mkdir -p "$VM/provisioned.qcow2.tmp/x"          # makes the snapshot copy fail
chmod 500 "$VM/provisioned.qcow2.tmp"
run up
if [ "$(id -u)" -eq 0 ]; then SKIP=$((SKIP + 1)); echo "skip - snapshot failure (running as root)"
else
    check "up fails when the snapshot fails" fails
    check "a failed snapshot is not marked provisioned" grep -q 'PROVISIONED="0"' "$VM/runtime.env"
    check "no partial snapshot is left" gone "$VM/provisioned.qcow2"
fi
chmod 700 "$VM/provisioned.qcow2.tmp" 2>/dev/null

# 10: exclude patterns are for rsync, not for the local shell
new exclude
printf 'exclude = " *.db, bin ,s?b/[ab]"\n%s\n' "$(cat "$P/.dfvm.toml")" > "$P/.dfvm.toml"
mkdir "$P/sub"; touch "$P/a.db" "$P/b.db" "$P/sub/a"
run up; run sync;     check "sync works" ok
check "exclude patterns reach rsync unexpanded" logged "--exclude=*.db --exclude=bin --exclude=s?b/[ab] "

# 11: spaces (and a quote) in the data directory
new spaces "my data's dir"
run up;               check "up works with a space in the data directory" ok
check "...and provisions" exists "$VM/provisioned.qcow2"
check "ssh gets the key path" logged "-i ${DFVM_DATA_DIR}/vms/proj/id_ed25519 -o"
printf '#!/bin/sh\nfor a; do echo "arg: $a"; done >> "$STUB_LOG"\n' > "$T/ssh"; chmod +x "$T/ssh"
( cd "$P" && PATH="$T:${ROOT}/tests/stubs:$PATH" "${ROOT}/bin/dfvm" ssh uname >/dev/null 2>&1 </dev/null )
check "...as one argument" logged "arg: ${DFVM_DATA_DIR}/vms/proj/id_ed25519"
if RSYNC="$(PATH="$REAL_PATH" command -v rsync)"; then
    : > "$STUB_LOG"; mkdir -p "$T/bin"; ln -s "$RSYNC" "$T/bin/rsync"; cp "$T/ssh" "$T/bin/ssh"
    ( cd "$P" && PATH="$T/bin:$PATH" "${ROOT}/bin/dfvm" sync >/dev/null 2>&1 </dev/null )
    check "...also through the real rsync" eq "$(grep -c "^arg: ${DFVM_DATA_DIR}/vms/proj/id_ed25519$" "$STUB_LOG")" 2
else SKIP=$((SKIP + 1)); echo "skip - real rsync not installed"; fi
run test unit;        check "test works" ok
run restore;          check "restore works" ok
run up; run down;     check "down is clean" says "✓ stopped"
run destroy --yes;    check "destroy works" gone "$VM"

# 12: the wait for SSH ends when it says it does
new sshwait
check "the short ConnectTimeout is the one ssh uses" eq "$(PATH="$REAL_PATH" ssh -F none -G -o ConnectTimeout=2 -o ConnectTimeout=5 x 2>/dev/null | grep '^connecttimeout')" "connecttimeout 2"
t=$SECONDS; DFVM_BOOT_TIMEOUT=2 STUB_SSH_DOWN=1 run up
check "up fails when the guest never answers" fails
check "...and says so" says "did not answer over SSH"
check "...on time" [ $((SECONDS - t)) -le 15 ]
check "ssh is given the short ConnectTimeout first" logged "ssh -o ConnectTimeout=2 -p"
run status;           check "...leaving the VM running" says "RUNNING"
run up;               check "up resumes once it answers" ok
new bootdeath
( for _ in $(seq 100); do [ -s "$VM/vm.pid" ] && break; sleep 0.1; done; kill "$(cat "$VM/vm.pid")" ) & 
t=$SECONDS; STUB_SSH_DOWN=1 run up
check "up notices a VM that died while booting" says "stopped while booting"
check "...without waiting" [ $((SECONDS - t)) -le 15 ]

# 15: only a taken SSH port is worth another try
boots() { grep -c -e -daemonize "$STUB_LOG"; }
new qemufail
STUB_QEMU_FAIL="cannot set up guest memory" run up
check "up fails when QEMU cannot start" fails
check "...with QEMU's own message" says "qemu: cannot set up guest memory"
check "...not blaming the port" silent "port"
check "...after one try" eq "$(boots)" 1
check "...leaving no log behind" gone "$VM/.qemu-stderr"
: > "$STUB_LOG"
STUB_QEMU_FAIL=port run up; check "a taken SSH port is retried" ok
check "...quietly" silent "forwarding rule"
new noports
STUB_QEMU_FAIL=ports run up; check "running out of ports is reported" says "could not find a free port for SSH"
check "...after 8 tries" eq "$(boots)" 8
printf 'ssh_port = 45999\n%s\n' "$(cat "$P/.dfvm.toml")" > "$P/.dfvm.toml"; : > "$STUB_LOG"
STUB_QEMU_FAIL=ports run up; check "a taken pinned port is named" says "pinned ssh_port 45999"
check "...after one try" eq "$(boots)" 1
STUB_QEMU_FAIL="no kvm" run up; check "another failure with a pinned port is not blamed on it" silent "pinned"
check "...but shown" says "qemu: no kvm"

# 4: stale pidfile naming an unrelated process
new stalepid
run up; run down
for c in "down --force" restore "destroy --yes"; do
    sleep 600 & victim=$!; BG+=("$victim")
    echo "$victim" > "$VM/vm.pid"
    run status;       check "stale pid is not RUNNING" says "stopped"
    # shellcheck disable=SC2086
    run $c;           check "'$c' succeeds with a stale pid" ok
    check "'$c' leaves the unrelated process alone" alive "$victim"
done

# a VM whose arguments ps cannot read
new hiddenargs
run up; mkdir "$T/bin"
printf '#!/bin/sh\necho "(qemu-system-x86_)"\n' > "$T/bin/ps"
printf '#!/bin/sh\necho "me qemu $2 5 %s 1 -rw------- w"\n' "$VM/vm.pid" > "$T/bin/fstat"
chmod 755 "$T/bin/ps" "$T/bin/fstat"
PATH="$T/bin:$PATH" run status; check "a VM with unreadable arguments is RUNNING" says "RUNNING"

# 5: provisioning is retried
new hookfail
STUB_HOOK_RC=1 run up;  check "up fails when the hook fails" fails
STUB_HOOK_RC=1 run up;  check "up fails again while the hook is broken" fails
run up;               check "up retries once the hook is fixed" ok
check "...and snapshots" exists "$VM/provisioned.qcow2"
check "...and records it" grep -q 'PROVISIONED="1"' "$VM/runtime.env"

# stopping: a request can get lost, and a kill must not pass for a clean stop
new stop
run up; : > "$STUB_LOG"
STUB_POWEROFF=late run down
check "down repeats a lost power-off request" says "✓ stopped"
check "...without killing the VM" silent "killed"
run up
DFVM_STOP_TIMEOUT=2 STUB_POWEROFF=ignore run down
check "down says so when it had to kill the VM" says "was killed"
check "...and why" says "did not power off within 2s"
check "...and does not report a normal stop" silent "✓ stopped"
run status;           check "...but the VM is stopped" says "stopped"
run up
DFVM_STOP_TIMEOUT=2 STUB_POWEROFF=refuse run down
check "down reports a guest it cannot reach" says "did not answer over SSH within 2s"
run up
STUB_POWEROFF=ignore run down --force
check "down --force does not wait or warn" eq "$RC$(grep -c -e warning -e waiting <<<"$OUT")" 00
DFVM_STOP_TIMEOUT=soon run status; check "a bad DFVM_STOP_TIMEOUT is an error" fails

new stopsnap
DFVM_STOP_TIMEOUT=2 STUB_POWEROFF=ignore run up
check "up fails if it had to kill the VM before the snapshot" fails
check "...and takes no snapshot" gone "$VM/provisioned.qcow2"
check "...and does not mark it provisioned" grep -q 'PROVISIONED="0"' "$VM/runtime.env"
run up;               check "up recovers by provisioning again" ok
check "...with a snapshot" exists "$VM/provisioned.qcow2"

new concurrent
( cd "$P" && STUB_HOOK_SLEEP=3 "${ROOT}/bin/dfvm" up >/dev/null 2>&1 </dev/null ) & first=$!
for _ in $(seq 100); do logged "stdin: echo hook" && break; sleep 0.1; done
run up;               check "concurrent up is refused" says "already in progress"
wait "$first";        check "first up is unaffected" eq "$?" 0

new sharedkey   # two VMs of one project, brought up at once for the first time
mkdir "$T/bin"
printf '#!/bin/sh\necho ssh-keygen >> "$STUB_LOG"\nsleep 1\nexec %s "$@"\n' "$(command -v ssh-keygen)" > "$T/bin/ssh-keygen"
chmod +x "$T/bin/ssh-keygen"
printf '[vms.a]\n[vms.key]\n' > "$P/.dfvm.toml"
( cd "$P" && PATH="$T/bin:$PATH" "${ROOT}/bin/dfvm" up --vm a >/dev/null 2>&1 </dev/null ) & first=$!
PATH="$T/bin:$PATH" run up --vm key
check "parallel first up of a sibling VM works" ok
wait "$first";        check "...for both VMs" eq "$?" 0
check "the shared key is generated once" eq "$(grep -c '^ssh-keygen' "$STUB_LOG")" 1

# 6: two directories, one name
new owner
run up
mkdir -p "$T/other/proj"; cp "$P/.dfvm.toml" "$T/other/proj/"; P1="$P"
P="$T/other/proj"
for c in status up "destroy --yes"; do
    # shellcheck disable=SC2086
    run $c;           check "same-named directory: '$c' refused" says "already used by another directory"
done
check "first project's VM survives" exists "$VM/disk.qcow2"
P="$P1"; run status;  check "owner still works" says "RUNNING"
mv "$P1" "$T/other/moved"; P="$T/other/moved"
printf 'name = "proj"\n%s\n' "$(cat "$P/.dfvm.toml")" > "$P/.dfvm.toml"
run status;           check "a moved project keeps its VM" says "RUNNING"

# 7: names
new names
for n in ../../x a/b .. "a b" "a,b"; do
    printf 'name = "%s"\n[vms.Documents]\n' "$n" > "$P/.dfvm.toml"
    run destroy --yes; check "name '$n' rejected" says "invalid project name"
done

# 8: arguments
new args
run up
for c in "destroy --help" "destroy -h" "destroy --dry-run" "destroy default" "restore now" "down --froce" "up --help"; do
    # shellcheck disable=SC2086
    run $c;           check "'$c' leaves the VM alone" exists "$VM/disk.qcow2"
    run status;       check "...and running" says "RUNNING"
done
run destroy --help;   check "--help shows usage" says "USAGE:"
run destroy --dry-run; check "unknown flag is an error" fails
if command -v script >/dev/null; then
    OUT="$(cd "$P" && tty_run 'n\r' "'${ROOT}/bin/dfvm' destroy")"
    check "destroy asks on a terminal" says "Destroy VM"
    check "...'n' keeps the VM" exists "$VM/disk.qcow2"
fi
run destroy;          check "destroy without a terminal does not ask" gone "$VM"

# 1: base image protection
new base
run up; run down
if [ -e "$ACCEL_DEV" ]; then
    sum="$(cksum < "$BASE")"
    run build-base --force; check "rebuild refused while a clone depends on the base" says "proj/default"
    rm "$VM/runtime.env"
    run build-base --force; check "...even without runtime.env" says "proj/default"
    check "base untouched" eq "$(cksum < "$BASE")" "$sum"
    mv "$BASE" "$BASE.away"
    run build-base;   check "...even if the base file was removed by hand" says "proj/default"
    mv "$BASE.away" "$BASE"
    run destroy --yes
    run build-base --force; check "rebuild proceeds, download fails" says "Download failed"
    check "release checksums are looked up" logged "/iso-images/md5.txt"
    check "a failed rebuild keeps the old base" exists "$BASE"
    new basequote "o'brien data"
    rm "$BASE"; run build-base; check "download fails" says "Download failed"
    check "a failed build cleans up in a directory with a quote" eq "$(ls -A "$DFVM_DATA_DIR/images")" ""
else SKIP=$((SKIP + 1)); echo "skip - base image tests (no ${ACCEL_DEV})"; fi

# --- ISO download (14): real curl on local files -----------------------------
if ( PATH="$REAL_PATH"; command -v curl && command -v bzip2 ) >/dev/null; then
    new fetch
    S="$T/srv"; mkdir -p "$S"; echo iso > "$S/x.iso"; bzip2 -k "$S/x.iso"
    fetch() {   # fetch SUMFILE [MODE] [ISO]
        rm -f "$T"/out.iso*
        OUT="$(PATH="$REAL_PATH" "${ROOT}/lib/installer/fetch-dfly-image.sh" "$T/out.iso" \
            "file://$S/${3:-x.iso.bz2}" "file://$S/$1" ${2:+"$2"} 2>&1)"; RC=$?
    }
    md5="$(dfvm_hash md5 < "$S/x.iso.bz2")"; zero="${md5//?/0}"
    printf 'MD5 (gui-x.iso.bz2) = %s\nMD5 (x.iso.bz2) = %s\n' "$zero" "$md5" > "$S/md5.txt"
    fetch md5.txt;    check "ISO matching md5.txt is accepted" says "Checksum verified"
    check "...and unpacked" cmp -s "$T/out.iso" "$S/x.iso"
    printf 'MD5 (x.iso.bz2) = %s\n' "$zero" > "$S/bad.txt"
    for m in required optional; do
        fetch bad.txt $m; check "ISO not matching is refused ($m)" says "Checksum mismatch"
        check "...and not kept" eq "$RC$(ls "$T" | grep -c out.iso)" 10
    done
    fetch none.txt;   check "missing checksum list is an error" says "No checksum for x.iso.bz2"
    check "...before downloading" silent "Downloading"
    printf 'MD5 (other.iso.bz2) = %s\n' "$md5" > "$S/other.txt"
    fetch other.txt;  check "ISO missing from the list is an error" fails
    fetch none.txt optional; check "...but only a warning when optional" ok
    check "...which says so" says "will not be verified"
    echo "$(dfvm_hash sha256 < "$S/x.iso.bz2")  x.iso.bz2" > "$S/x.iso.bz2.sha256"
    fetch x.iso.bz2.sha256; check "snapshot .sha256 is accepted" says "Checksum verified"
    echo "$zero$zero  x.iso.bz2" > "$S/x.iso.bz2.sha256"
    fetch x.iso.bz2.sha256; check "...and enforced" says "Checksum mismatch"
    fetch none.txt optional nope.bz2; check "missing ISO is a failed download" says "Download failed"
else SKIP=$((SKIP + 1)); echo "skip - ISO download tests (no curl or bzip2)"; fi

# --- snapshot channel: development builds only ------------------------------
new channel
iso() { echo "<a href=\"DragonFly-x86_64-$1.iso.bz2\">DragonFly-x86_64-$1.iso.bz2</a> 2026"; }
picks() { STUB_LISTING="$1" run build-base --snapshot; }
picks "$(iso 20270102-REL-v6.6.0-3-gaaaaaaaaaa; iso 20270101-DEV-v6.7.0-200-gbbbbbbbbbb
         iso 20270101-DEV-v6.7.0-1000-gcccccccccc; iso 20261231-DEV-v6.7.0-1001-gdddddddddd
         iso 20270103-REL-v6.8.0rc1-9-geeeeeeeeee)"
check "--snapshot takes the newest DEV build, not a newer REL one" says "snapshot      : 20270101-DEV-v6.7.0-1000-gcccccccccc"
picks "$(iso 20270102-REL-v6.6.0-3-gaaaaaaaaaa)"
check "no DEV build is an error" fails
check "...which says so" says "could not find a DEV snapshot ISO"
picks "$(for i in $(seq 900); do iso "20270101-DEV-v6.7.0-$i-gaaaaaaaaaa"; done)"
check "a long listing works" says "snapshot      : 20270101-DEV-v6.7.0-900-gaaaaaaaaaa"

# --- release candidates: a version the mirror doesn't have --------------------
new rc
list="$(iso 20270101-REL-v7.0.0rc1-9-gaaaaaaaaaa; iso 20270101-REL-v7.0.0rc1-10-gbbbbbbbbbb
        iso 20261231-REL-v7.0.0rc1-11-gcccccccccc; iso 20270102-REL-v7.0.0rc2-1-gdddddddddd
        iso 20270103-DEV-v7.0.0rc1-1-geeeeeeeeee; iso 20270104-REL-v7.0.0rc10-1-gffffffffff)"
rel() { : > "$STUB_LOG"; STUB_LISTING="$list" run build-base --version "$@"; }
rel 7.0.0rc1;         check "a version not on the mirror: its newest release-branch build" says "snapshot      : 20270101-REL-v7.0.0rc1-10-gbbbbbbbbbb"
check "...for a base with that version's name" says "images/dfly-7.0.0rc1-base.qcow2"
rel 7.0.0rc2;         check "...works for any version" says "snapshot      : 20270102-REL-v7.0.0rc2-1-gdddddddddd"
for v in 7.0.0 7.0.0rc 7.0x0rc1 9.9.9; do
    rel $v;           check "--version $v matches nothing: an error" says "found no DragonFlyBSD $v"
done
rm "$BASE"; rel 6.4.2; check "a release comes from the mirror" unlogged "assets/releases"
STUB_NO_MD5=1 rel 7.0.0rc1; check "mirror unreachable: no guessing" unlogged "assets/releases"
DFVM_DOWNLOAD_URL=http://x/y.iso.bz2 rel 7.0.0rc1; check "DFVM_DOWNLOAD_URL wins" unlogged "assets/releases"
if [ -e "$ACCEL_DEV" ]; then
    rel 7.0.0rc1;     check "its .sha256 is looked up" logged "20270101-REL-v7.0.0rc1-10-gbbbbbbbbbb.iso.bz2.sha256"
    # Whole builds, from cached ISOs.
    mkdir -p "$T/bin" "$DFVM_DATA_DIR/cache"; printf '#!/bin/sh\n' > "$T/bin/sleep"; chmod +x "$T/bin/sleep"
    : > "$DFVM_DATA_DIR/cache/dfly-snapshot-20270101-REL-v7.0.0rc1-10-gbbbbbbbbbb.iso"
    export STUB_CONSOLE="DONE WITH PHASE 1.\nDONE WITH PHASE 2.\n"
    PATH="$T/bin:$PATH" DFVM_DISK_SIZE=1M rel 7.0.0rc1; check "a release candidate builds" ok
    check "...and its build is recorded" grep -qx 20270101-REL-v7.0.0rc1-10-gbbbbbbbbbb "$DFVM_DATA_DIR/images/dfly-7.0.0rc1.buildid"
    : > "$DFVM_DATA_DIR/cache/dfly-7.0.0rc1.iso"
    PATH="$T/bin:$PATH" DFVM_DISK_SIZE=1M rel 7.0.0rc1 --force; check "a cached release ISO is used as is" unlogged curl
    check "...and the old build record goes" gone "$DFVM_DATA_DIR/images/dfly-7.0.0rc1.buildid"
    unset STUB_CONSOLE
fi

# --- install phases: a failure ends the build, it does not hang -------------
new phase
: > "$T/disk"; : > "$T/iso"
phase() {   # phase N CONSOLE [VAR=VALUE...]: run-phase.sh with a guest printing CONSOLE
    local n="$1" con="$2"; shift 2
    OUT="$(env VM_DISK="$T/disk" VM_IMAGE="$T/iso" VM_DISK_SIZE=1M TMPDIR="$T" STUB_CONSOLE="$con" "$@" \
        "${ROOT}/lib/installer/run-phase.sh" "$n" "$T/iso" 2>&1 </dev/null)"; RC=$?
}
for n in 1 2; do
    phase $n "+ x\r\nDONE WITH PHASE $n.\r\n"; check "phase $n: done" ok
    phase $n "+ x\r\nnope\r\nPHASE $n FAILED (exit status 1).\r\n"; check "phase $n: a failed command is an error" fails
    check "...which says so" says "A command in the install script failed"
    phase $n "login: "; check "phase $n: power-off without the marker is an error" says "never reached"
    t=$SECONDS; phase $n "panic\r\n" STUB_HANG=1 VM_TIMEOUT=1; check "phase $n: a hung guest is an error" fails
    check "...which says so" says "still running after 1 seconds"
    check "...in time" [ $((SECONDS - t)) -lt 10 ]
done
phase 2 "DONE WITH PHASE 2.\r\n" STUB_HANG=1 VM_TIMEOUT=1; check "done, but never powers off: an error" fails
: > "$STUB_LOG"
phase 1 "DONE WITH PHASE 1.\r\n" STUB_LOADER=1; check "phase 1 works with a slow boot loader" ok
check "...which gets all its commands" eq "$(grep '^typed: ' "$STUB_LOG" | tr '\n' ' ')" \
    "typed: 9 typed: set console=comconsole typed: set vfs.root.mountfrom=cd9660:cd0 typed: boot "
DFVM_INSTALL_TIMEOUT=1h run status; check "a bad DFVM_INSTALL_TIMEOUT is an error" fails

# The guest scripts, with nothing but these stubs in PATH: the first command fails.
mkdir "$T/bin"
for c in fdisk ed;        do printf '#!/bin/sh\nexit 7\n' > "$T/bin/$c"; done
for c in sleep sync; do printf '#!/bin/sh\n' > "$T/bin/$c"; done
printf '#!/bin/sh\necho powered off\n' > "$T/bin/poweroff"; chmod +x "$T/bin"/*
for s in phase1-install phase2-update; do
    sed "s|/sbin/poweroff|poweroff|" "${ROOT}/lib/installer/$s.sh" > "$T/$s.sh"
    OUT="$(PATH="$T/bin" /bin/sh "$T/$s.sh" 2>&1)"; RC=$?
    check "$s: a failing command is reported" says "FAILED (exit status 7)."
    check "...and the guest powers off" says "powered off"
done

# --- config parser (9) -----------------------------------------------------
new parser
parse() {   # parse EXPR: load stdin as config, print EXPR (evaluated)
    cat > "$P/.dfvm.toml"
    OUT="$(cd "$P" && bash -c 'set -euo pipefail; source "$1/lib/config.sh"; source "$1/lib/lifecycle.sh"
        load_project_config; _select_vm "${VMSEL:-default}"; eval "printf %s \"$2\""' _ "$ROOT" "$1" 2>&1)"; RC=$?
}
VMSEL=web; export VMSEL
parse '$CFG_memory ${PCFG_memory} ${DFVM_VMS_DECLARED[*]}' <<<$'memory = "8G"\n[vms.web]  # front\nmemory = "2G"'
check "table header with a comment" eq "$OUT" "2G 8G web"
unset VMSEL
parse '$(_forward_hostfwd_args)' <<<$'forward_ports = [  # c\n  "8080:80", # web\n\n  "5432:5432",\n]\ncpus = 2'
check "multi-line array" eq "$OUT" ",hostfwd=tcp::8080-:80,hostfwd=tcp::5432-:5432"
parse '$(_forward_hostfwd_args)' <<<'forward_ports = ["8080:80", "5432:5432"] # c'
check "one-line array" eq "$OUT" ",hostfwd=tcp::8080-:80,hostfwd=tcp::5432-:5432"
parse '$(_forward_hostfwd_args)' <<<'forward_ports = "8080:80,5432:5432"'
check "ports as a string" eq "$OUT" ",hostfwd=tcp::8080-:80,hostfwd=tcp::5432-:5432"
parse '$CFG_exclude' <<<'exclude = ["bin", "a#b"]'
check "exclude as an array" eq "$OUT" "bin,a#b"
parse '${DFVM_TESTS[unit-short]}' <<<$'[tests]\nunit-short = "go test -short"'
check "dashed test name" eq "$OUT" "go test -short"
parse '${DFVM_TESTS[a b]}' <<<$'[tests]\n"a b" = "x"'
check "quoted test name" eq "$OUT" "x"
parse '${DFVM_TESTS[t]}' <<<$'[tests]\nt = "go test -run \\"Foo\\" # x\\\\y" # c'
check "escapes in a string" eq "$OUT" 'go test -run "Foo" # x\y'
parse '${DFVM_TESTS[t]}' <<<$'[tests]\nt = \'grep "a\\.b" f\''
check "literal string" eq "$OUT" 'grep "a\.b" f'
parse '$CFG_memory/$CFG_cpus' <<<$'memory = 8G # c\r\ncpus = 4\r'
check "bare values and CRLF" eq "$OUT" "8G/4"
while IFS= read -r bad; do
    parse x <<<"$(printf '%b' "$bad")"
    check "rejected: $bad" fails
    check "...with a location" says ".dfvm.toml:"
done <<'BAD'
this is junk
memory = "8G" junk
memory = "8G
memory = ["8G"]
memory = """8G"""
forward_ports = ["1:1" "2:2"]
forward_ports = [\n"1:1",
forward_ports = ["1:1,2:2"]
[[vms.web]]
[test]
memroy = "8G"
[tests]\nt = ["a"]
[tests]\nt = "a\\.b"
BAD
OUT=""; parse '$CFG_image_version' < "$ROOT/examples/.dfvm.toml"
check "the example config loads" eq "$OUT" "6.4.2"

echo; echo "${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
[ "$FAIL" -eq 0 ]
