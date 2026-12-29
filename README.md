# dfvm

Reusable, dependency-light tooling for creating and using **DragonFlyBSD VMs** on
QEMU — built once per machine, then consumed by any number of projects. It runs on
Linux, with KVM, and on DragonFlyBSD itself, with NVMM.

It is a single shell CLI (`dfvm`) plus a small library. No daemon, no
Terraform, no Vagrant: just `bash`, `qemu-system-x86_64`, and `genisoimage`.

![dfvm demo](docs/demo.gif)

*Clone a throwaway DragonFlyBSD VM, change it, then `dfvm restore` rolls the disk
back to its pristine provisioned snapshot — the change is gone.*

## Model

```
        dfvm build-base            (run ONCE per machine, ~10-15 min)
                 |
                 v
   shared base image in ~/.local/share/dfvm/images/dfly-<ver>-base.qcow2
                 |  COW clone (seconds)
        +--------+--------+----------------+
        v                 v                v
   project-A VM      project-B VM     project-C VM
   (own disk, own provision hook, throwaway / restorable)
```

- **Base image** = a generic, provisioned DragonFlyBSD install (Go, git, rsync,
  doas, etc.). Built once via the unattended PFI installer (OS install + base
  packages, adapted from [golang/build](https://github.com/golang/build/tree/master/env/dragonfly-amd64)).
- **Per-project VMs** are copy-on-write clones of that base. Spinning one up is a
  `qemu-img create -b base.qcow2 ...` away — seconds, not minutes.
- Each consuming project carries **only** a `.dfvm.toml` config and a
  `.dfvm/provision.sh` hook. None of the VM machinery lives in the project.

## Quick start (consuming project)

One time per machine:

```sh
dfvm build-base            # fetch release ISO + unattended install -> base image
dfvm build-base --snapshot # ...or build from the latest DEV snapshot instead
```

In any project that has a `.dfvm.toml` (see `examples/`):

```sh
dfvm up                    # COW-clone base, boot, run ./.dfvm/provision.sh
dfvm sync                  # rsync project into the VM
dfvm test phase4           # run a named test from [tests] in the config
dfvm ssh                   # interactive shell (or: dfvm ssh 'uname -a')
dfvm restore               # reset this project's VM to freshly-provisioned
dfvm down                  # stop the VM
dfvm destroy               # delete this project's VM clone (base untouched);
                           # asks first on a terminal, -y/--yes skips the question
```

## Base images & versions

Base images are keyed by version and live side by side under
`~/.local/share/dfvm/images/dfly-<version>-base.qcow2`. You can build and keep
as many as you like:

```sh
dfvm build-base                  # default release -> dfly-6.4.2-base.qcow2
dfvm build-base --version 6.6.0  # another release -> dfly-6.6.0-base.qcow2
dfvm build-base --snapshot       # latest DEV build -> dfly-snapshot-base.qcow2
dfvm list                        # show every base image + project VM
```

The **default** version is `6.4.2` (override globally with `DFVM_VERSION`). Plain
`build-base` builds it, and a project with no `image_version` consumes it.

Each project selects its base with `image_version` in `.dfvm.toml`
(`"6.4.2"`, `"6.6.0"`, `"snapshot"`, …). A VM is a copy-on-write clone of the
chosen base, so different projects can run on different bases at the same time.
`--snapshot` is a *rolling* alias: rebuilding it advances to the newest DEV build
(the resolved build is recorded in `images/dfly-snapshot.buildid`).

A release candidate is built by its version, `build-base --version X.Y.0rcN`. If the
mirror has no such release, dfvm takes the newest build of that version from the
release branch in the snapshot directory. This base is rolling too: `--force` picks up
a newer build, and `images/dfly-<version>.buildid` says which one you have.

Rebuilding a base (`--force`) is refused while any project clone still depends on it —
destroy those clones first. The old base is kept until its replacement is complete.

Guests boot with `-cpu host`, so on a KVM host with nested virtualization enabled
they can themselves run hardware-accelerated VMs (e.g. DragonFly's NVMM). NVMM itself
has no nested virtualization.

## The project contract

A consuming repo carries two files (templates in `examples/`):

| File | Purpose |
|------|---------|
| `.dfvm.toml`        | base `image_version`, resources, ssh/sync settings, `forward_ports`, optional `[vms.*]` tables, named test commands |
| `.dfvm/provision.sh`| one-time per-clone setup run over SSH as root (the old "phase 3") |

VM state is keyed by project name (`name`, or the directory's basename). If two
directories resolve to the same name, `dfvm` refuses to run in the second one while
the first still has VMs; give one of them its own `name`.

The config is a subset of TOML: strings (`"..."` with escapes, or literal `'...'`),
bare numbers, arrays for `forward_ports` and `exclude`, and the `[tests]` and
`[vms.NAME]` tables. Anything else is reported as an error, never ignored.

The SSH port listens on `127.0.0.1` only, because the base image's root password is
the well-known `root`. `forward_ports` listen on every host interface, so forward
the guest's port 22 there only if other machines should be able to log in.

If the provision hook fails, the VM is left running so you can inspect it; fix the
hook and run `dfvm up` again to retry.

## Multiple VMs per project

A project is a single VM by default. To run several at once (e.g. a server and a
client, or a small cluster), declare a `[vms.NAME]` table per VM. Each is an
independent COW clone that inherits the project-level settings and overrides only
what it needs:

```toml
name = "cluster"
image_version = "snapshot"
memory = "4G"            # project-wide default for every VM

[vms.web]
forward_ports = ["8080:80"]

[vms.db]
memory = "8G"            # overrides the default just for this VM
forward_ports = ["5432:5432"]
```

Once more than one VM is declared, per-project commands take a selector:

```sh
dfvm up --vm web         # or: -n web
dfvm ssh -n db 'uname -a'
dfvm status              # no selector => shows every VM
dfvm down --all          # act on all (not valid for ssh)
dfvm destroy -n web
```

Selector flags come first, before any command-specific flags or `ssh`/`test`
arguments. SSH ports are auto-allocated so VMs never collide there, but give each
VM its **own** `forward_ports` host ports — two VMs can't bind the same host port
simultaneously. Clones live under `~/.local/share/dfvm/vms/<project>/<vm>/`
and share one per-project SSH key. (Projects created before multi-VM support are
migrated into a `default/` instance automatically on first use.)

See [`docs/DESIGN.md`](docs/DESIGN.md) for the full architecture and rationale.

## Testing a kernel

`dfvm run` runs a command, or a test from `[tests]`, in a new VM each time, and says how
it ended. It needs a VM that was provisioned with `dfvm up`, and leaves that one alone.

```sh
dfvm run --kernel /usr/obj/usr/src/sys/X86_64_GENERIC --times 4 mytest
dfvm run --timeout 60 -- 'sysctl debug.panic=1'
```

```
run 1: PANIC after 1 s (panic: sysctl_debug_panic)
```

| Result | Meaning |
|--------|---------|
| `PASS`, `FAIL` | the command returned 0, or something else |
| `PANIC` | the kernel panicked, or entered its debugger |
| `REBOOT`, `GONE` | the VM started again, or its QEMU ended |
| `TIMEOUT`, `HANG` | the time is up (`--timeout`, 600 seconds if not given), and the VM still answers, or doesn't |

"before the test" after a result means that the VM never got that far, for example
because the kernel doesn't boot. `dfvm run` succeeds only if every run is a `PASS`.

The output and the console of each run are saved in `.dfvm/results/<date>/`. After a
panic, a hang or a timeout the console also has what the kernel debugger says to `trace`,
`show registers`, `ps`, `show lockedvnodes` and `show tokens`.

`--kernel` takes an installed kernel (`/boot/kernel`) or the object directory of a kernel
build. To use such a kernel in the VM of `dfvm up`, and to get at its console:

```sh
dfvm kernel /boot/kernel   # install it next to the stock one, and boot it
dfvm kernel --stock        # go back
dfvm console               # the serial console, until Ctrl-C
dfvm console trace         # type a line, print the answer
dfvm console --break       # enter the kernel debugger, even if the VM hangs
dfvm console --log         # everything since the VM was started
```

## Install

What the host needs:

| Host | Tools | Acceleration |
|------|-------|--------------|
| Linux (Debian/Ubuntu) | `apt-get install qemu-system-x86 genisoimage qemu-utils curl bzip2 rsync` | `/dev/kvm`; your user in the group `kvm` |
| DragonFlyBSD | `pkg install bash cdrkit-genisoimage curl flock qemu rsync` | `kldload nvmm`; your user in the group `nvmm` |

```sh
make install      # symlinks bin/dfvm into ~/.local/bin
make uninstall
```

dfvm picks the accelerator by the host's operating system; there is nothing to set.

## Migrating from `dfly-vm`

This tool was previously named `dfly-vm`. The rename is handled automatically:

- **State** under `~/.local/share/dfly-vm` is moved to `~/.local/share/dfvm` on
  first run, with each clone's copy-on-write backing chain repointed to the new
  location (do a `dfvm down` first if a VM is still running).
- **Config** is read from `.dfvm.toml`, but a legacy `.dfly-vm.toml` (and a
  `.dfly-vm/provision.sh` hook) is still accepted, so projects can rename at
  their own pace.
- **Environment** overrides may still use the old `DFLY_*` names; the `DFVM_*`
  equivalents take precedence.

## Status

The full CLI is implemented: config loader, base-image builder (release +
snapshot channels), and the per-project lifecycle are all in place — the port
from the go-synth scripts is complete (no `TODO(port)` markers remain).
`build-base --snapshot` is validated end to end against a 6.7 DEV snapshot
(boots the installer, runs both phases, produces a base image). Expect rough
edges until each path has more real-world mileage. See `docs/DESIGN.md` for the
architecture.
