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

## The project contract

A consuming repo carries two files (templates in `examples/`):

| File | Purpose |
|------|---------|
| `.dfly-vm.toml`        | resources, ssh/sync settings, named test commands |
| `.dfly-vm/provision.sh`| one-time per-clone setup run over SSH as root (the old "phase 3") |

See [`docs/DESIGN.md`](docs/DESIGN.md) for the full architecture and rationale.

## Install

```sh
make install      # symlinks bin/dfly-vm into ~/.local/bin
make uninstall
```

## Status

Scaffold. The CLI surface, config loader, and project contract are defined;
the lifecycle/build implementations are being ported from the proven go-synth
scripts. See `docs/DESIGN.md` and the `TODO(port)` markers in `lib/`.
