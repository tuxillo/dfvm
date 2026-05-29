#!/bin/sh
# .dfly-vm/provision.sh — project-specific, one-time setup for a fresh VM clone.
#
# Runs ONCE over SSH as root the first time `dfly-vm up` boots the clone (this is
# the old go-synth "phase 3"). The base image already has go, git, rsync, doas.
# Keep this idempotent — `dfly-vm restore` resets to the post-provision state.
set -eu

echo "==> provisioning $(hostname)"

# Passwordless doas (root) — needed by tests that require privilege.
if [ ! -f /usr/local/etc/doas.conf ]; then
    echo "permit nopass keepenv root" > /usr/local/etc/doas.conf
fi

# Example: build sandbox dirs and a ports tree (go-synth-style).
# mkdir -p /build/Workers
# [ -d /usr/dports ] || git clone --depth 1 https://github.com/DragonFlyBSD/DPorts.git /usr/dports

# Example: Go environment.
# mkdir -p /root/go /root/.cache/go-build

echo "==> provisioning complete"
