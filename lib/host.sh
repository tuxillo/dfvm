#!/usr/bin/env bash
# dfvm — what depends on the host's operating system.
#
# dfvm runs on Linux, with KVM, and on DragonFlyBSD, with NVMM. What differs between
# them belongs here; all other code is the same on both. Sourced by config.sh, and by
# the installer scripts, which run as processes of their own.

# One more difference, which no function can hide: on DragonFlyBSD `while read ...;
# done < <(cmd)` can lose lines. lseek() succeeds on a FIFO there, so bash reads ahead
# and can't go back. Collect the output with `mapfile -t lines < <(cmd)` instead.

# The QEMU accelerator of this host. Its device is /dev/<name>.
dfvm_host_accel() {
    case "$(uname -s)" in
        DragonFly) echo nvmm ;;
        *)         echo kvm ;;
    esac
}

# How to get the tools dfvm needs, and access to the accelerator.
dfvm_host_help() {
    case "$(uname -s)" in
        DragonFly)
            echo "  Tools: pkg install bash cdrkit-genisoimage curl flock qemu rsync"
            echo "  NVMM:  kldload nvmm, and add your user to the group nvmm" ;;
        *)
            echo "  Tools: sudo apt-get install qemu-system-x86 genisoimage qemu-utils curl bzip2 rsync"
            echo "  KVM:   enable virtualization in the firmware, and add your user to the group kvm" ;;
    esac
}

# Print the hash of stdin. $1 is md5 or sha256. GNU has md5sum, BSD has md5.
dfvm_hash() {
    if command -v "${1}sum" >/dev/null 2>&1; then
        "${1}sum" | cut -d' ' -f1
    else
        "$1" -q
    fi
}

# True if there is a tool for dfvm_hash $1.
dfvm_has_hash() {
    command -v "${1}sum" >/dev/null 2>&1 || command -v "$1" >/dev/null 2>&1
}
