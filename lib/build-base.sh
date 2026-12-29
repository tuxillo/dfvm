#!/usr/bin/env bash
# dfvm — base image builder (Layer 1).
#
# Produces the shared golden image dfvm_base_image_path() by running the
# unattended PFI installer: fetch ISO -> phase 1 (OS install) -> phase 2
# (generic base packages). NO project-specific provisioning here (that is the
# per-project provision.sh hook, run at `up`).
#
# Orchestration adapted from go-synth auto-install.sh (phases 1+2 ONLY). The
# per-phase QEMU/PFI machinery lives in lib/installer/ (ported verbatim from the
# proven go-synth scripts, rewired to dfvm's cache layout).

# Directory holding the ported installer scripts.
_installer_dir() { echo "${DFVM_ROOT}/lib/installer"; }

# Fail early with a clear message if a required host tool is missing.
_build_base_check_deps() {
    local missing=0 c accel
    for c in qemu-system-x86_64 genisoimage qemu-img curl bunzip2; do
        if ! command -v "$c" >/dev/null 2>&1; then
            echo "error: required tool not found: $c" >&2
            missing=1
        fi
    done
    for c in sha256 md5; do
        if ! dfvm_has_hash "$c"; then
            echo "error: required tool not found: ${c}sum or ${c}" >&2
            missing=1
        fi
    done
    accel="$(dfvm_host_accel)"
    if [ ! -e "/dev/${accel}" ]; then
        echo "error: /dev/${accel} not present — hardware acceleration is required." >&2
        missing=1
    fi
    if [ "$missing" -ne 0 ]; then
        echo >&2
        dfvm_host_help >&2
        return 1
    fi
}

# List (as <project>/<vm>) the clones that depend on base image $1. The backing
# file recorded in each qcow2 is authoritative; runtime.env is consulted too, in
# case an image can't be read. Searches at any depth, so it covers both the
# per-VM layout and the old flat one.
_base_dependents() {
    local base="$1" f ref dir
    local -a files=()
    [ -d "$DFVM_VMS_DIR" ] || return 0
    mapfile -t files < <(find "${DFVM_VMS_DIR}/" \( -name runtime.env -o -name '*.qcow2' \) 2>/dev/null)
    for f in "${files[@]}"; do
        # shellcheck disable=SC1090
        case "$f" in
            */runtime.env) ref="$(. "$f"; echo "${BASE_IMAGE:-}")" ;;
            *)             ref="$(_qcow2_backing "$f")" ;;
        esac
        if [ -n "$ref" ] && { [ "$ref" = "$base" ] || [ "$ref" -ef "$base" ]; }; then
            dir="$(dirname "$f")"
            echo "${dir#"${DFVM_VMS_DIR}/"}"
        fi
    done | sort -u
}

# Fail, naming the culprits, if any clone depends on base image $1.
_refuse_if_base_in_use() {
    local deps
    deps="$(_base_dependents "$1")"
    [ -n "$deps" ] || return 0
    echo "error: cannot build ${1} — these VM clones depend on it:" >&2
    printf '%s\n' "$deps" | sed 's/^/         /' >&2
    echo "       run 'dfvm destroy' in each of those projects first." >&2
    return 1
}

cmd_build_base() {
    local version="$DFVM_VERSION" force=0 snapshot=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --version)  version="$2"; shift 2 ;;
            --snapshot) snapshot=1; shift ;;
            --force)    force=1; shift ;;
            *) echo "build-base: unknown arg '$1'" >&2; return 1 ;;
        esac
    done
    # `--version snapshot` is an alias for the snapshot channel.
    [ "$version" = "snapshot" ] && snapshot=1

    local iso base url installer sum_url sum_mode="required" buildid="" fn=""
    if [ "$snapshot" -eq 1 ]; then
        version="snapshot"
        echo "Resolving latest DragonFlyBSD DEV snapshot..."
        if ! fn="$(dfvm_snapshot_latest_filename DEV)"; then
            echo "error: could not find a DEV snapshot ISO in:" >&2
            echo "       ${DFVM_SNAPSHOT_BASE_URL}/" >&2
            return 1
        fi
    else
        iso="$(dfvm_iso_path "$version")"
        url="$(dfvm_download_url "$version")"
        # The mirror lists the MD5 sums of all releases in one file. A URL set by
        # hand may well point somewhere without one.
        sum_url="${url%/*}/md5.txt"
        [ -z "$DFVM_DOWNLOAD_URL" ] || sum_mode="optional"
        # Not a release (yet)? Release candidates are only in the snapshot directory.
        if [ -z "$DFVM_DOWNLOAD_URL" ] && [ ! -f "$iso" ] && dfvm_not_released "$version"; then
            if ! fn="$(dfvm_snapshot_latest_filename REL "$version")"; then
                echo "error: found no DragonFlyBSD ${version}. It is not a release in:" >&2
                echo "       ${url%/*}/" >&2
                echo "       and there is no release-branch build (REL-v${version}) in this" >&2
                echo "       directory, or it can't be reached:" >&2
                echo "       ${DFVM_SNAPSHOT_BASE_URL}/" >&2
                return 1
            fi
            echo "note: ${version} is not a release on the mirror; using its newest release-branch build"
        fi
    fi
    if [ -n "$fn" ]; then
        # From the snapshot directory. Key the cached ISO by its build id, so a re-run
        # of the same build reuses the download, while the base keeps the rolling name
        # ("snapshot", or the version).
        buildid="${fn#DragonFly-x86_64-}"; buildid="${buildid%.iso.bz2}"
        url="${DFVM_SNAPSHOT_BASE_URL}/${fn}"
        sum_url="${url}.sha256"
        iso="${DFVM_CACHE_DIR}/dfly-snapshot-${buildid}.iso"
    fi
    base="$(dfvm_base_image_path "$version")"
    installer="$(_installer_dir)"

    echo "========================================"
    echo "dfvm: building base image for DragonFlyBSD ${version}"
    echo "========================================"
    [ -n "$buildid" ] && echo "  snapshot      : ${buildid}"
    echo "  installer ISO : ${iso}"
    echo "  base image    : ${base}"
    echo "  resources     : mem=${DFVM_MEMORY} cpus=${DFVM_CPUS} disk=${DFVM_DISK_SIZE}"
    echo

    _build_base_check_deps || return 1

    if [ -f "$base" ]; then
        if [ "$force" -eq 0 ]; then
            echo "error: base image already exists: ${base}" >&2
            echo "       remove it or pass --force to rebuild." >&2
            return 1
        fi
        # The old base stays in place until the new one is complete, so a failed
        # download or install doesn't leave the machine without any.
        echo "note: --force given; ${base} will be replaced once the build succeeds"
    fi
    # Refuse to change the base under existing clones: an overlay is only valid on
    # top of the exact image it was created from. This applies even if the base
    # file is gone — a rebuilt one would make those clones look usable again, but
    # corrupt.
    _refuse_if_base_in_use "$base" || return 1

    mkdir -p "$DFVM_CACHE_DIR" "$DFVM_IMAGES_DIR"

    # Working area for the in-progress disk + phase ISOs. Promoted to $base only
    # on full success; cleaned up otherwise.
    local build_dir="${DFVM_IMAGES_DIR}/.build-${version}.$$"
    local work_disk="${build_dir}/disk.qcow2"
    local phase1_iso="${build_dir}/phase1.iso"
    local phase2_iso="${build_dir}/phase2.iso"
    mkdir -p "$build_dir"

    # Clean the working area however we leave: normal return, error, or a Ctrl-C
    # mid-install. The path is baked into the trap now (not read at fire time) so
    # it survives even when this function's locals are out of scope. EXIT covers
    # normal/error exit; INT/TERM re-exit so the EXIT handler still runs — a plain
    # RETURN trap (the previous approach) never fired on SIGINT, orphaning the dir.
    trap "rm -rf $(printf '%q' "$build_dir")" EXIT
    trap 'exit 130' INT TERM

    # --- Fetch installer ISO -------------------------------------------------
    "${installer}/fetch-dfly-image.sh" "$iso" "$url" "$sum_url" "$sum_mode" || return 1

    # run-phase.sh reads the disk / installer ISO / resources from the env.
    export VM_DISK="$work_disk"
    export VM_IMAGE="$iso"
    export VM_MEMORY="$DFVM_MEMORY"
    export VM_CPUS="$DFVM_CPUS"
    export VM_DISK_SIZE="$DFVM_DISK_SIZE"
    export VM_TIMEOUT="$DFVM_INSTALL_TIMEOUT"

    # --- Phase 1: OS installation -------------------------------------------
    echo
    echo "========================================"
    echo "Phase 1: OS Installation (~5-7 min)"
    echo "========================================"
    "${installer}/make-phase-iso.sh" "${installer}/phase1-install.sh" "$phase1_iso" || return 1
    "${installer}/run-phase.sh" 1 "$phase1_iso" || return 1
    echo "✓ Phase 1 complete: OS installed"
    sleep 2

    # --- Phase 2: generic base packages -------------------------------------
    echo
    echo "========================================"
    echo "Phase 2: Base Packages (~3-5 min)"
    echo "========================================"
    "${installer}/make-phase-iso.sh" "${installer}/phase2-update.sh" "$phase2_iso" || return 1
    "${installer}/run-phase.sh" 2 "$phase2_iso" || return 1
    echo "✓ Phase 2 complete: base packages installed"
    sleep 2

    # --- Promote the finished disk to the golden base image ------------------
    echo
    echo "Finalizing base image..."
    # Check again: a project may have cloned the old base during the build.
    _refuse_if_base_in_use "$base" || return 1
    if ! mv "$work_disk" "$base"; then
        echo "error: failed to move finished disk to ${base}" >&2
        return 1
    fi

    # Record which snapshot the rolling base was built from (its name alone can't
    # tell you). First non-comment line is the build id, for easy parsing.
    rm -f "${DFVM_IMAGES_DIR}/dfly-${version}.buildid"
    if [ -n "$buildid" ]; then
        cat > "${DFVM_IMAGES_DIR}/dfly-${version}.buildid" <<EOF
# resolved snapshot backing $(basename "$base")
${buildid}
${url}
EOF
    fi

    echo
    echo "========================================"
    echo "Base image ready"
    echo "========================================"
    echo "  ${base}"
    echo "  Size: $(du -h "$base" | cut -f1)"
    echo
    echo "Next: in a project with a .dfvm.toml, run 'dfvm up'."
}
