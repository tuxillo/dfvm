#!/usr/bin/env bash
# dfvm — run a kernel of our own in a VM.
#
# The kernel goes to /boot/kernel.dfvm in the guest, next to the stock one, and
# default_kernel tells the boot loader to use it. That has to be in /boot/dloader.menu:
# the loader's menu is made from it, and loader.conf is only read after that.

DFVM_KERNEL_NAME="kernel.dfvm"

# Collect the kernel in directory $1 and its modules, as links, in VM_HOME/kernel. $1 is
# an installed kernel (/boot/kernel), or the object directory of a kernel build.
_collect_kernel() {
    local dir kernel to="${VM_HOME}/kernel"
    dir="$(readlink -f "$1")"
    kernel="${dir}/kernel.stripped"; [ -f "$kernel" ] || kernel="${dir}/kernel"
    if [ ! -f "$kernel" ]; then
        echo "error: no kernel in '${1}'" >&2
        echo "       want a directory such as /boot/kernel, or .../sys/X86_64_GENERIC of a build" >&2
        return 1
    fi
    rm -rf "$to"
    mkdir -p "$to" && ln -s "$kernel" "${to}/kernel" &&
        find "$dir" -name '*.ko' -type f -exec ln -sf {} "$to" \;
}

# Install the kernel in VM_HOME/kernel in the running guest, for the next boot. Without
# debug information: with it, /boot can be too small. The loader is told last, so an
# installation that breaks off leaves the stock kernel in use.
_install_kernel() {
    # One line without single quotes or `!`, because root's shell in the guest is csh.
    local script="set -e; new=/boot/${DFVM_KERNEL_NAME}; tmp=/var/tmp/${DFVM_KERNEL_NAME};"
    script+=' rm -rf /boot/dloader.menu $new $tmp; mkdir $new $tmp; cd $tmp; tar --no-fflags -xf -;'
    script+=' for f in *; do objcopy --strip-debug $f $new/$f; done; cd /; rm -rf $tmp;'
    script+=' grep -q ^autoboot_delay /boot/loader.conf || echo autoboot_delay=1 >> /boot/loader.conf;'
    script+=" echo set default_kernel=${DFVM_KERNEL_NAME} > /boot/dloader.menu;"
    script+=' echo include defaults/dloader.menu >> /boot/dloader.menu; sync'
    echo "Installing the kernel and $(($(ls "${VM_HOME}/kernel" | wc -l) - 1)) modules..."
    dfvm_ssh_opts_batch "$SSH_PORT"
    if ! tar -C "${VM_HOME}/kernel" -chf - . |
        ssh "${SSH_OPTS[@]}" root@localhost "/bin/sh -c '${script}'"; then
        echo "error: could not install the kernel in '${VM_LABEL}'" >&2
        return 1
    fi
}

# Print the version of the kernel the guest is running. Fails, saying so, unless that is
# the one in /boot/$1, which can be a pattern.
_running_kernel() {
    local got
    dfvm_ssh_opts_batch "$SSH_PORT"
    got="$(ssh "${SSH_OPTS[@]}" root@localhost 'sysctl -n kern.bootfile kern.version' </dev/null)" || return 1
    # shellcheck disable=SC2053
    if [[ "${got%%$'\n'*}" != /boot/$1/kernel ]]; then
        echo "error: '${VM_LABEL}' is running ${got%%$'\n'*}, not /boot/${1}/kernel" >&2
        return 1
    fi
    sed -n 2p <<< "$got"
}

# dfvm kernel DIR | --stock
cmd_kernel() {
    local name="$DFVM_KERNEL_NAME" version
    if [ "$#" -ne 1 ]; then
        echo "error: 'dfvm kernel' takes the directory of a kernel, or --stock" >&2
        return 1
    fi
    _require_running || return 1
    if [ "$1" = "--stock" ]; then
        name=kernel
        dfvm_ssh_opts_batch "$SSH_PORT"
        ssh "${SSH_OPTS[@]}" root@localhost 'rm -f /boot/dloader.menu; sync' </dev/null || return 1
    else
        _collect_kernel "$1" && _install_kernel || return 1
    fi
    echo "Restarting '${VM_LABEL}'..."
    # 2: it had to be killed. Go on, the kernel is on its disk already.
    _stop_vm || [ "$?" -eq 2 ] || return 1
    cmd_up && version="$(_running_kernel "$name")" || return 1
    echo "✓ '${VM_LABEL}' runs ${version}"
}
