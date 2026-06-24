# dfly-vm

Reusable, dependency-light tooling for creating and using **DragonFlyBSD VMs** on
QEMU/KVM — built once per machine, then consumed by any number of projects.

It is a single shell CLI (`dfly-vm`) plus a small library. No daemon, no
Terraform, no Vagrant: just `bash`, `qemu-system-x86_64`, and `genisoimage`.

## Model

```
        dfly-vm build-base            (run ONCE per machine, ~10-15 min)
                 |
                 v
   shared base image in ~/.local/share/dfly-vm/images/dfly-<ver>-base.qcow2
                 |  COW clone (seconds)
        +--------+--------+----------------+
        v                 v                v
   project-A VM      project-B VM     project-C VM
   (own disk, own provision hook, throwaway / restorable)
```

- **Base image** = a generic, provisioned DragonFlyBSD install (Go, git, rsync,
  doas, etc.). Built once via the unattended PFI installer (3-phase boot,
  adapted from [golang/build](https://github.com/golang/build/tree/master/env/dragonfly-amd64)).
- **Per-project VMs** are copy-on-write clones of that base. Spinning one up is a
  `qemu-img create -b base.qcow2 ...` away — seconds, not minutes.
- Each consuming project carries **only** a `.dfly-vm.toml` config and a
  `.dfly-vm/provision.sh` hook. None of the VM machinery lives in the project.

## Quick start (consuming project)

One time per machine:

```sh
dfly-vm build-base            # fetch release ISO + unattended install -> base image
dfly-vm build-base --snapshot # ...or build from the latest DEV snapshot instead
```

In any project that has a `.dfly-vm.toml` (see `examples/`):

```sh
dfly-vm up                    # COW-clone base, boot, run ./.dfly-vm/provision.sh
dfly-vm sync                  # rsync project into the VM
dfly-vm test phase4           # run a named test from [tests] in the config
dfly-vm ssh                   # interactive shell (or: dfly-vm ssh 'uname -a')
dfly-vm restore               # reset this project's VM to freshly-provisioned
dfly-vm down                  # stop the VM
dfly-vm destroy               # delete this project's VM clone (base untouched)
```

## Base images & versions

Base images are keyed by version and live side by side under
`~/.local/share/dfly-vm/images/dfly-<version>-base.qcow2`. You can build and keep
as many as you like:

```sh
dfly-vm build-base                  # default release -> dfly-6.4.2-base.qcow2
dfly-vm build-base --version 6.6.0  # another release -> dfly-6.6.0-base.qcow2
dfly-vm build-base --snapshot       # latest DEV build -> dfly-snapshot-base.qcow2
dfly-vm list                        # show every base image + project VM
```

The **default** version is `6.4.2` (override globally with `DFLY_VERSION`). Plain
`build-base` builds it, and a project with no `image_version` consumes it.

Each project selects its base with `image_version` in `.dfly-vm.toml`
(`"6.4.2"`, `"6.6.0"`, `"snapshot"`, …). A VM is a copy-on-write clone of the
chosen base, so different projects can run on different bases at the same time.
`--snapshot` is a *rolling* alias: rebuilding it advances to the newest DEV build
(the resolved build is recorded in `images/dfly-snapshot.buildid`). Rebuilding a
base (`--force`) is refused while any project clone still depends on it — destroy
those clones first.

Guests boot with `-cpu host`, so on a KVM host with nested virtualization enabled
they can themselves run hardware-accelerated VMs (e.g. DragonFly's NVMM).

## The project contract

A consuming repo carries two files (templates in `examples/`):

| File | Purpose |
|------|---------|
| `.dfly-vm.toml`        | base `image_version`, resources, ssh/sync settings, `forward_ports`, named test commands |
| `.dfly-vm/provision.sh`| one-time per-clone setup run over SSH as root (the old "phase 3") |

See [`docs/DESIGN.md`](docs/DESIGN.md) for the full architecture and rationale.

## Install

```sh
make install      # symlinks bin/dfly-vm into ~/.local/bin
make uninstall
```

## Status

The full CLI is implemented: config loader, base-image builder (release +
snapshot channels), and the per-project lifecycle are all in place — the port
from the go-synth scripts is complete (no `TODO(port)` markers remain).
`build-base --snapshot` is validated end to end against a 6.5 DEV snapshot
(boots the installer, runs both phases, produces a base image). Expect rough
edges until each path has more real-world mileage. See `docs/DESIGN.md` for the
architecture.
