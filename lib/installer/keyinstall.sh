#!/bin/sh
# First-boot SSH key installer (guest-side PFI script).
#
# Runs ONCE on a fresh per-project clone, auto-executed via PFI (the base image
# is left "armed" by phase2-update.sh). It installs the project's SSH public key
# (carried on the attached CD as ssh_key.pub) into root's authorized_keys, then
# disarms PFI and powers off so dfly-vm can boot the clone normally and reach it
# over key-based SSH to run the project's provision hook.
#
# This is the distilled key-injection half of go-synth's phase3 provision script;
# everything else (project setup) now lives in the per-project provision.sh hook.
#
# IMPORTANT: Uses /bin/sh (not bash) - must be POSIX compatible.

set -ex

echo "============================================"
echo "First boot: installing project SSH key"
echo "============================================"

# Disarm PFI so this only runs once.
rm -f /etc/pfi.conf

# PFI startup does not have full PATH
export PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/games:/usr/local/sbin:/usr/local/bin:/usr/pkg/sbin:/usr/pkg/bin:/root/bin

# Find ssh_key.pub on whichever CD carries it (mirrors go-synth phase3).
SSH_KEY_FILE=""
for cd in cd0 cd1 cd2; do
    if [ -e "/dev/${cd}" ]; then
        mkdir -p /tmp/dfly-vm-cd
        if mount_cd9660 "/dev/${cd}" /tmp/dfly-vm-cd 2>/dev/null; then
            if [ -f /tmp/dfly-vm-cd/ssh_key.pub ]; then
                SSH_KEY_FILE="/tmp/dfly-vm-cd/ssh_key.pub"
                echo "  Found SSH key on ${cd}"
                break
            fi
            umount /tmp/dfly-vm-cd 2>/dev/null || true
        fi
    fi
done

if [ -n "${SSH_KEY_FILE}" ] && [ -f "${SSH_KEY_FILE}" ]; then
    echo "  Installing SSH public key..."
    mkdir -p /root/.ssh
    cat "${SSH_KEY_FILE}" >> /root/.ssh/authorized_keys
    chmod 700 /root/.ssh
    chmod 600 /root/.ssh/authorized_keys
    umount /tmp/dfly-vm-cd 2>/dev/null || true
    echo "  SSH key installed"
else
    echo "  WARNING: no ssh_key.pub found on any CD; key auth will not work" >&2
fi

echo "DONE WITH KEY INSTALL."
sync
sleep 2

# Power off so the orchestrator can boot the clone normally for provisioning.
poweroff
sleep 86400
