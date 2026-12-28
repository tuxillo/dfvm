#!/usr/bin/env bash
# Regression tests for dfvm. No VM is booted: qemu-system, ssh, rsync and curl are
# stubs (tests/stubs), all state lives in a temp dir. qemu-img, genisoimage,
# ssh-keygen and flock are the real tools.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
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
new() {   # new NAME: fresh data dir and project dir for one scenario
    T="${TMP}/$1"; P="${T}/proj"
    export DFVM_DATA_DIR="${T}/data" STUB_LOG="${T}/log"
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
sed -i '1i name = "proj"' "$P/.dfvm.toml"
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
    OUT="$(cd "$P" && echo n | script -qec "'${ROOT}/bin/dfvm' destroy" /dev/null 2>&1)"
    check "destroy asks on a terminal; 'n' keeps the VM" exists "$VM/disk.qcow2"
fi
run destroy;          check "destroy without a terminal does not ask" gone "$VM"

# 1: base image protection
new base
run up; run down
if [ -e /dev/kvm ]; then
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
    check "a failed rebuild keeps the old base" exists "$BASE"
else SKIP=$((SKIP + 1)); echo "skip - base image tests (no /dev/kvm)"; fi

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
