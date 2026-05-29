#!/usr/bin/env bash
# Build a PFI (Platform Firmware Interface) ISO for automated DragonFlyBSD work.
#
# When an ISO containing a pfi.conf is present during boot, DragonFlyBSD's PFI
# mechanism auto-executes the named script. We use this for the unattended
# install phases AND for first-boot SSH-key injection.
#
# Ported VERBATIM from go-synth make-phase-iso.sh (the genisoimage layout +
# pfi.conf are load-bearing); only the config.sh dependency was removed so it is
# purely argument-driven.
#
# Usage:
#   make-phase-iso.sh <script-path> <output-iso> [data-dir]
#
# Example:
#   make-phase-iso.sh phase1-install.sh phase1.iso
#   make-phase-iso.sh keyinstall.sh keyinstall.iso /tmp/key-data
set -euo pipefail

# Parse arguments
if [ "$#" -lt 2 ]; then
    echo "Usage: $0 <script-path> <output-iso> [data-dir]" >&2
    echo "" >&2
    echo "Example: $0 phase1-install.sh phase1.iso" >&2
    echo "Example: $0 keyinstall.sh keyinstall.iso /tmp/key-data" >&2
    exit 1
fi

SCRIPT_PATH="$1"
OUTPUT_ISO="$2"
DATA_DIR="${3:-}"  # Optional data directory to include in ISO

# Validate inputs
if [ ! -f "${SCRIPT_PATH}" ]; then
    echo "Error: Script not found: ${SCRIPT_PATH}" >&2
    exit 1
fi

if ! command -v genisoimage &> /dev/null; then
    echo "Error: genisoimage not found. Install it with:" >&2
    echo "  sudo apt-get install genisoimage" >&2
    exit 1
fi

# Get script basename for pfi.conf
SCRIPT_NAME="$(basename "${SCRIPT_PATH}")"

# Create temporary directory for ISO contents
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TEMP_DIR}"' EXIT

echo "Creating PFI ISO: ${OUTPUT_ISO}"
echo "  Script: ${SCRIPT_PATH}"

# Copy script to temp directory
cp "${SCRIPT_PATH}" "${TEMP_DIR}/${SCRIPT_NAME}"
chmod +x "${TEMP_DIR}/${SCRIPT_NAME}"

# Copy optional data directory if provided
if [ -n "${DATA_DIR}" ] && [ -d "${DATA_DIR}" ]; then
    echo "  Including data from: ${DATA_DIR}"
    cp -r "${DATA_DIR}"/* "${TEMP_DIR}/" 2>/dev/null || true
fi

# Create pfi.conf
cat > "${TEMP_DIR}/pfi.conf" <<EOF
# PFI Configuration
# This tells DragonFlyBSD installer to automatically execute the script
pfi_script=${SCRIPT_NAME}
EOF

# Generate ISO
genisoimage -r -o "${OUTPUT_ISO}" "${TEMP_DIR}" > /dev/null 2>&1

echo "✓ ISO created: ${OUTPUT_ISO}"
echo "  Size: $(du -h "${OUTPUT_ISO}" | cut -f1)"
