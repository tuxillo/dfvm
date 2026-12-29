# dfvm — design

## Goal

Extract DragonFlyBSD VM provisioning out of any single project into a reusable
tool, so that:

1. The expensive OS install happens **once per machine** (a shared base image).
2. Each project gets a **fresh, isolated, ephemeral VM** that is a cheap
   copy-on-write clone of that base.
3. A consuming project carries **no VM machinery** — only a config file and a
   provisioning hook.

This is the result of a deliberate decision to *not* use Terraform/libvirt or
Vagrant: DragonFlyBSD has no cloud-init image and weak Vagrant/Packer support,
so the hard part (the unattended install) must be solved with the PFI installer
either way. Standard tooling would only wrap that workaround while fighting the
COW restore loop. See the conversation history that produced this repo.

## Decisions (locked)

- **Ephemeral per-project VMs**, cloned from a shared base image. Clean
  isolation; instant spin-up; matches the existing restore-from-snapshot loop.
- **Installed CLI on `$PATH`** (`dfvm`), single source of truth. Projects
  reference it + carry a tiny config. No git submodules, no vendored scripts.
- **Dependency-light**: `bash`, `qemu-system-x86_64`, `genisoimage`. Nothing else.
- **Two hosts, one code path**: Linux with KVM and DragonFlyBSD with NVMM. What has to
  differ is in `lib/host.sh` (the accelerator, the hash tools, the advice when something
  is missing). Elsewhere, use what works the same on both: no `sed -i`, no `setsid`, and
  `mapfile` instead of a `while read` loop on a process substitution. The tests run on
  both, and check the QEMU options for both on either one.
- **QEMU usermode (SLIRP) networking**, no bridge/tap. Needs no root or host
  network setup, and per-VM host-port forwarding is what lets many project VMs
  run at once (the auto-allocated SSH port rides on this). SSH is always
  forwarded, on `127.0.0.1` only (the base image has a well-known root password);
  other guest ports are reached only via `forward_ports` in `.dfvm.toml` (expanded
  into `hostfwd` clauses at boot), which listen on every host interface.
  Tradeoffs: no VM-to-VM connectivity, host→guest only on forwarded ports.
- **One or many VMs per project.** A project is a single VM by default; it may
  declare additional VMs in `[vms.NAME]` tables, each an independent COW clone
  that inherits the project-level config and overrides only what it needs. Every
  per-project command takes a `-n/--vm NAME` selector (or `--all`); with no
  `[vms.*]` table the single VM is named `default` and no selector is required.
  SSH ports auto-allocate (never collide), but `forward_ports` host ports are
  per-VM and must be distinct across concurrently-running VMs.

- **The console is a file and a named pipe.** QEMU logs the serial console to
  `console.log`, and types what is written to `console.in`; `monitor.in` leads to QEMU's
  monitor, which is needed for the NMI that stops a hung kernel. Everything about
  panics and the kernel debugger is built on that: no agent in the guest, no extra tool.

## Layers

### Layer 1 — base image (generic, no project specifics)

`dfvm build-base` runs the unattended installer and produces a golden image.
Ported from go-synth's `auto-install.sh`, but **only phases 1 and 2**:

Two ISO channels feed this. A **release** (default, `--version V`) has a
version-derivable URL on the mirror and is verified against the mirror's
`md5.txt`; that catches a damaged download, but not a compromised mirror. (With a
custom `DFVM_DOWNLOAD_URL`, a missing `md5.txt` is only a warning.) A **snapshot**
(`--snapshot`) is the newest DEV build; its filename embeds a date + git revision,
so the exact ISO is discovered by listing the snapshot directory (which also holds
release-branch builds, marked REL; `--snapshot` skips those), verified against
its published `.sha256`, and cached under the rolling `snapshot` alias
(`dfly-snapshot-base.qcow2`, with `dfly-snapshot.buildid` recording the resolved
build). If the mirror's `md5.txt` has no release V, `--version V` takes the newest REL
build of version V from the snapshot directory, in the same way; that is how release
candidates are built. Everything downstream is identical — phases 1+2 don't care
which channel produced the ISO.


- **Phase 1** (`phase1-install.sh`): partition, disklabel, `newfs`/`newfs_hammer2`,
  `cpdup` base system, configure boot loader / fstab / rc.conf / sshd.
- **Phase 2** (`phase2-update.sh`): `pkg update/upgrade`, install the generic
  base toolchain (`go bash git rsync curl wget doas`).

Phase 3 from go-synth (the go-synth-specific provisioning) does **NOT** belong in
the base. It becomes the per-project `provision.sh` hook (Layer 2).

The PFI mechanism (boot a CD whose script auto-runs, then `poweroff`) is
orchestrated by `run-phase.sh` + `make-phase-iso.sh` — port these verbatim; they
encode the golang/build console/boot incantations that are known to work.

A phase counts as done only if its script printed `DONE WITH PHASE N.`. If a command
in it fails, the script prints `PHASE N FAILED` and powers off, and `build-base`
stops with an error. A guest that hangs or panics is stopped after
`DFVM_INSTALL_TIMEOUT` seconds (3600 per phase).

### Layer 2 — per-project ephemeral VM

`dfvm up` (run inside a project dir):

1. Read `./.dfvm.toml`.
2. Require the requested base image version in the cache (else tell the user to
   run `dfvm build-base --version X`). **Never silently rebuild.**
3. COW-clone the base into the project's VM dir:
   `qemu-img create -f qcow2 -F qcow2 -b <base> <project-disk>`.
4. Create a per-project swap disk.
5. Boot daemonized with an **auto-allocated free SSH port** (do not hardcode
   2222 — multiple project VMs may run at once). Persist the chosen port to the
   project's runtime statefile.
6. Wait for SSH, then run `.dfvm/provision.sh` over SSH once, and mark the
   clone as provisioned (so a later `restore` resets to the provisioned state,
   not the bare base).

### Layer 3 — test runs

`dfvm run` has a VM of its own next to the one of `up`, in the directory `run/` of that
VM. Every run starts from a new overlay, so no run sees what another one left:

`provisioned.qcow2` (from `up`) ← `run/kernel.qcow2` (own kernel installed) ← `run/disk.qcow2`

`kernel.qcow2` is made again only if the kernel or the provisioned image has changed.
While the command runs over SSH, dfvm watches the console log for a panic or a second
boot, and QEMU for its end; SSH alone can't tell those apart from a broken connection.

An own kernel is installed as `/boot/kernel.dfvm`, without debug information, because
`/boot` is small. `default_kernel` is set in `/boot/dloader.menu`: the boot loader reads
`loader.conf` too late for it. The stock kernel stays in the loader's reach, and
`dfvm kernel --stock` only removes that file.

## On-disk layout (shared per-user cache)

Defined in `lib/config.sh`. Uses XDG dirs.

```
${XDG_DATA_HOME:-~/.local/share}/dfvm/
├── cache/
│   └── dfly-<ver>.iso                 # downloaded + decompressed installer ISO
├── images/
│   └── dfly-<ver>-base.qcow2          # the golden base (built once)
└── vms/
    └── <project-name>/
        ├── id_ed25519[.pub]           # SSH key, shared by every VM in the project
        ├── project-dir                # directory that owns this project name
        └── <vm-name>/                 # one dir per VM ("default" if none declared)
            ├── disk.qcow2             # COW clone (backing = base image)
            ├── swap.qcow2
            ├── provisioned.qcow2      # post-provision snapshot (for `restore`)
            ├── vm.pid
            ├── runtime.env            # allocated SSH port, provisioned flag
            ├── console.log            # the serial console since the VM was started
            ├── console.in, monitor.in # named pipes: its input, and QEMU's monitor
            └── run/                   # the VM of `dfvm run`: the same files, and
                └── kernel.qcow2       #   the provisioned image with an own kernel
```

Project name defaults to the basename of the project directory; override with
`name =` in `.dfvm.toml`. VM names come from the `[vms.NAME]` tables (or the
implicit `default`). A pre-multi-VM project whose state sat directly under
`vms/<project>/` is migrated into `vms/<project>/default/` on first use.

## CLI surface

| Command | Behavior |
|---------|----------|
| `dfvm build-base [--version V]` | one-time: fetch release ISO (or a release candidate's, from the snapshot directory) → phases 1+2 → cache base image |
| `dfvm build-base --snapshot` | same, but from the newest DEV snapshot; rolling base `dfly-snapshot-base.qcow2` (consume with `image_version = "snapshot"`) |
| `dfvm up`            | clone base → boot → run provision hook |
| `dfvm ssh [cmd...]`  | interactive shell, or run a command over SSH |
| `dfvm sync`          | rsync project dir → `sync_path` in the VM |
| `dfvm test [name]`   | run a named command from `[tests]` (no name → list them) |
| `dfvm run [options] TEST` | run a test in a new VM, with `--kernel DIR` and `--times N`, and tell PASS, FAIL, PANIC, REBOOT, GONE, TIMEOUT and HANG apart; also `-- COMMAND` |
| `dfvm kernel DIR`    | install a kernel in the VM and boot it; `--stock` goes back |
| `dfvm console [LINE]` | the serial console, or type LINE and print the answer; `--break` enters the kernel debugger, `--log` prints everything |
| `dfvm status`        | running? pid? ssh port? |
| `dfvm restore`       | reset this project's clone to provisioned state |
| `dfvm down`          | stop the VM: ask the guest to power off, and kill QEMU (with a warning) if it hasn't after `DFVM_STOP_TIMEOUT` seconds (120), or 30 if it never answers |
| `dfvm destroy`       | delete this project's clone (base untouched); confirms on a terminal unless `--yes` |
| `dfvm list`          | list base images and per-project VMs (grouped by project) in the cache |

Per-project commands accept a leading `-n`/`--vm NAME` selector, or `--all`
(invalid for `ssh` and `console`). When a project declares more than one VM the selector is
required, except `status`, which defaults to reporting every VM.

## Forward compatibility

`build-base` is exactly the artifact a future Packer step would emit, and the
config/provision split survives unchanged if VMs ever move to a remote KVM host
via Terraform/libvirt. Nothing here is a dead end.
