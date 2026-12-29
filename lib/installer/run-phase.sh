#!/usr/bin/env bash
# Boot QEMU for a single base-image install phase (host-side).
#
# Ported from go-synth run-phase.sh. The QEMU incantations are LOAD-BEARING and
# preserved verbatim: virtio-scsi disk + triple-CD layout for phase 1, and the
# loader commands (loader_input) that select the serial console on the installer boot.
#
# Rewired off go-synth's config.sh: the disk / installer-ISO / resources are read
# from the environment so build-base.sh can point them at dfvm's cache layout.
# Only phases 1 and 2 exist here (the base image is install + generic packages;
# go-synth's phase 3 became the per-project provision hook).
#
# Required environment:
#   VM_DISK        target disk image (created fresh by phase 1)
#   VM_IMAGE       installer ISO (decompressed)
#   VM_MEMORY      e.g. 8G        VM_CPUS   e.g. 4
#   VM_DISK_SIZE   e.g. 40G       (phase 1 only)
#   VM_TIMEOUT     seconds the phase may take before the VM is stopped (0: no limit)
#
# Usage:
#   run-phase.sh <phase-number> <phase-iso>

# The QEMU_ARGS arrays below hold single QEMU tokens that legitimately contain
# commas (e.g. nic,model=virtio); they are NOT comma-separated list items.
# shellcheck disable=SC2054
set -euo pipefail

# shellcheck source=lib/host.sh
source "$(dirname "${BASH_SOURCE[0]}")/../host.sh"

# Parse arguments
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <phase-number> <phase-iso>" >&2
    echo "" >&2
    echo "Example: $0 1 phase1.iso" >&2
    exit 1
fi

PHASE="$1"
PHASE_ISO="$2"

: "${VM_DISK:?run-phase.sh: VM_DISK must be set}"
: "${VM_IMAGE:?run-phase.sh: VM_IMAGE must be set}"
VM_MEMORY="${VM_MEMORY:-8G}"
VM_CPUS="${VM_CPUS:-4}"
VM_DISK_SIZE="${VM_DISK_SIZE:-40G}"
VM_TIMEOUT="${VM_TIMEOUT:-3600}"

# Validate inputs
if [ ! -f "${PHASE_ISO}" ]; then
    echo "Error: Phase ISO not found: ${PHASE_ISO}" >&2
    exit 1
fi

if [ "${PHASE}" != "1" ] && [ ! -f "${VM_DISK}" ]; then
    echo "Error: VM disk not found: ${VM_DISK}" >&2
    echo "Phase ${PHASE} requires an existing disk from Phase 1" >&2
    exit 1
fi

echo "============================================"
echo "Running Phase ${PHASE}"
echo "============================================"
echo "Phase ISO: ${PHASE_ISO}"
if [ "${PHASE}" != "1" ]; then
    echo "VM Disk: ${VM_DISK}"
fi
echo ""

# Build QEMU command based on phase
# Following golang/build approach: virtio-scsi disk, multiple -drive for CDs
QEMU_CMD="qemu-system-x86_64"
QEMU_ARGS=(
    -display none
    -serial stdio
    -monitor none
    -m "${VM_MEMORY}"
    -smp "${VM_CPUS}"
    -machine "accel=$(dfvm_host_accel)"
    -cpu host
    -net nic,model=virtio
    -net user
    -device virtio-scsi-pci,id=scsi0
)

case "${PHASE}" in
    1)
        # Phase 1: OS Installation
        # Need: installer ISO (boot), phase1 ISO (script), clean ISO (for cpdup)
        if [ ! -f "${VM_IMAGE}" ]; then
            echo "Error: Installer ISO not found: ${VM_IMAGE}" >&2
            exit 1
        fi

        # Create empty disk for installation
        echo "Creating VM disk: ${VM_DISK}..."
        qemu-img create -f qcow2 "${VM_DISK}" "${VM_DISK_SIZE}"

        QEMU_ARGS+=(
            -drive "file=${VM_DISK},if=none,format=qcow2,cache=none,id=myscsi"
            -device scsi-hd,drive=myscsi,bus=scsi0.0
            -drive "file=${VM_IMAGE},media=cdrom"      # cd0: Installer ISO (bootable)
            -drive "file=${PHASE_ISO},media=cdrom"     # cd1: Phase1 script
            -drive "file=${VM_IMAGE},media=cdrom"      # cd2: Clean ISO for cpdup
        )
        ;;

    2)
        # Phase 2: Package Updates
        # Need: disk (boot), phase2 ISO (script)
        QEMU_ARGS+=(
            -drive "file=${VM_DISK},if=none,format=qcow2,cache=none,id=myscsi"
            -device scsi-hd,drive=myscsi,bus=scsi0.0
            -drive "file=${PHASE_ISO},media=cdrom"     # cd0: Phase2 script
        )
        ;;

    *)
        echo "Error: Invalid phase: ${PHASE}" >&2
        echo "Valid phases: 1, 2" >&2
        exit 1
        ;;
esac

echo "Starting QEMU..."
echo "Command: ${QEMU_CMD} ${QEMU_ARGS[*]}"
echo ""
echo "The VM will automatically execute the phase script and power off."
echo "This may take several minutes..."
echo ""
echo "----------------------------------------"

# Capture the serial console to a log while still showing it live (tee), so we can
# confirm the guest actually reached its phase-completion marker. A zero QEMU exit
# alone is NOT proof of success: a guest that panics at mountroot (or is killed)
# can still exit 0, which previously promoted an empty/broken disk to a base image.
PHASE_LOG="$(mktemp "${TMPDIR:-/tmp}/dfly-phase${PHASE}.XXXXXX")"
# A guest that panics or hangs never powers off, so limit the time it gets.
# --foreground leaves QEMU in our process group, where it can use the terminal and
# gets the Ctrl-C.
LIMIT=(timeout --foreground "${VM_TIMEOUT}")

# What to type at the boot loader in phase 1: escape to its prompt (menu item 9),
# force the serial console, and boot. We also pin the root device to the installer CD:
# newer DragonFly (6.5/snapshot) no longer auto-discovers the live-CD root and
# otherwise panics at "mountroot> Root mount failed". cd0 is the installer ISO in this
# layout on every version, so setting it explicitly is correct for releases too.
#
# Wait for the menu first. What arrives before the loader has set up the serial port is
# lost, and how long that takes depends on the host.
loader_input() {
    until grep -q "Escape to loader prompt" "${PHASE_LOG}"; do sleep 0.2; done
    echo 9
    echo "set console=comconsole"
    echo "set vfs.root.mountfrom=cd9660:cd0"
    echo boot
}

set +e
if [ "${PHASE}" = "1" ]; then
    # Not a pipeline: if QEMU ends before there is a menu, nothing waits for the input.
    exec {LOADER_FD}< <(loader_input)
    LOADER_PID=$!
    "${LIMIT[@]}" "${QEMU_CMD}" "${QEMU_ARGS[@]}" <&"${LOADER_FD}" 2>&1 | tee "${PHASE_LOG}"
    EXIT_CODE=${PIPESTATUS[0]}
    kill "${LOADER_PID}" 2>/dev/null
    exec {LOADER_FD}<&-
else
    # Phase 2: Just boot normally.
    "${LIMIT[@]}" "${QEMU_CMD}" "${QEMU_ARGS[@]}" 2>&1 | tee "${PHASE_LOG}"
    EXIT_CODE=${PIPESTATUS[0]}
fi
set -e

echo "----------------------------------------"
echo ""

# The phase guest scripts echo "DONE WITH PHASE N." just before poweroff; require
# that marker on the console in addition to a clean exit. If a step fails they echo
# "PHASE N FAILED" and power off too.
if [ "${EXIT_CODE}" -eq 0 ] && grep -q "DONE WITH PHASE ${PHASE}\." "${PHASE_LOG}"; then
    echo "✓ Phase ${PHASE} completed successfully"
    rm -f "${PHASE_LOG}"
else
    echo "✗ Phase ${PHASE} did not complete" >&2
    if grep -q "DONE WITH PHASE ${PHASE}\." "${PHASE_LOG}"; then
        echo "  QEMU exited non-zero (${EXIT_CODE}) after the completion marker." >&2
    elif grep -q "^PHASE ${PHASE} FAILED" "${PHASE_LOG}"; then
        echo "  A command in the install script failed: it is the last one shown above" >&2
        echo "  the line 'PHASE ${PHASE} FAILED'." >&2
    elif [ "${EXIT_CODE}" -eq 124 ]; then
        echo "  It was still running after ${VM_TIMEOUT} seconds, so the VM was stopped." >&2
        echo "  The guest probably panicked or hung. If it was only slow, set" >&2
        echo "  DFVM_INSTALL_TIMEOUT to more seconds." >&2
    else
        echo "  The guest never reached the phase-${PHASE} completion marker —" >&2
        echo "  it likely panicked or hung (QEMU exit ${EXIT_CODE})." >&2
    fi
    echo "  Serial log kept for inspection: ${PHASE_LOG}" >&2
    exit 1
fi
