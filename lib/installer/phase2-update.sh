#!/bin/sh
# Phase 2: Update Packages and Install the Generic Base Toolchain (guest-side).
#
# Runs on the freshly-installed DragonFlyBSD system (booted from the new disk,
# auto-run via PFI). It:
#   - Updates the pkg database and upgrades all packages
#   - Installs the GENERIC base toolchain shared by every project
#   - Re-arms PFI so a per-project first boot can inject its SSH key
#
# Project-specific setup does NOT belong here — that is the per-project
# .dfvm/provision.sh hook, run over SSH at `dfvm up`.
#
# Ported VERBATIM from go-synth, which adapted
# https://github.com/golang/build/blob/master/env/dragonfly-amd64/phase2.sh
#
# IMPORTANT: Uses /bin/sh (not bash) - must be POSIX compatible
#
# Generic base packages:
#   go bash git rsync curl wget doas

set -ex

# If any step fails, say so and power off. Otherwise the guest would carry on to a
# login prompt, with run-phase.sh waiting for it on the host.
failed() {
    rc=$?
    set +ex
    echo ""
    echo "PHASE 2 FAILED (exit status ${rc})."
    sync
    sleep 2
    /sbin/poweroff   # PATH may not be set yet
    sleep 86400
}
trap failed EXIT

echo "============================================"
echo "Phase 2: Package Updates Starting"
echo "============================================"

# CRITICAL: Make PFI look for a CD again on the next boot. This leaves the base
# image "armed" so that the per-project first boot (dfvm up) can auto-run a
# PFI key-install ISO. Without this, that first-boot key injection won't run!
echo "Step 0: Re-arming PFI for the per-project first boot..."
echo '/REQUIRE/a
rm -f /etc/pfi.conf
.
w
q' | ed /etc/rc.d/pfi

# PFI startup does not have full PATH
export PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/games:/usr/local/sbin:/usr/local/bin:/usr/pkg/sbin:/usr/pkg/bin:/root/bin

# Give network time to initialize
echo "Waiting for network initialization..."
sleep 5

# Step 1: Update pkg repository metadata
echo "Step 1: Updating package repository..."
pkg update -f

# Step 2: Upgrade pkg itself first (in case of bugs)
echo "Step 2: Upgrading pkg..."
pkg upgrade -y pkg || true

# Step 3: Fix pkg 1.14 bug if needed
if [ ! -f /usr/local/etc/pkg/repos/df-latest.conf ]; then
    echo "Step 3: Fixing pkg configuration..."
    cp /usr/local/etc/pkg/repos/df-latest.conf.sample /usr/local/etc/pkg/repos/df-latest.conf
fi

# Step 4: Update package database again
echo "Step 4: Updating package database..."
pkg update

# Step 5: Upgrade all existing packages
echo "Step 5: Upgrading existing packages..."
pkg upgrade -fy

# Step 6: Install the generic base toolchain
echo "Step 6: Installing base packages..."
pkg install -y go bash git rsync curl wget doas

# Step 7: Verify installations
echo "Step 7: Verifying installations..."
echo "  Go version: $(go version)"
echo "  Bash version: $(/usr/local/bin/bash --version | head -n1)"
echo "  Git version: $(git --version)"
echo "  Rsync version: $(rsync --version | head -n1)"

# Step 8: Clean up package cache
echo "Step 8: Cleaning package cache..."
pkg clean -y
pkg autoremove -y

echo ""
echo "============================================"
echo "Phase 2: Package Updates Complete!"
echo "============================================"
echo "Packages installed:"
pkg info | grep -E '^(go|bash|git|rsync|curl|wget|doas)-' || true
echo ""
trap - EXIT
echo "DONE WITH PHASE 2."
sync
echo "Shutting down; base image build is complete..."
sleep 2

# Power off so the orchestrator can finalize the base image
poweroff
sleep 86400
