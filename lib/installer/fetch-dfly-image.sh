#!/usr/bin/env bash
# Fetch + decompress a DragonFlyBSD installer ISO (host-side).
#
# Ported from go-synth fetch-dfly-image.sh, rewired to be argument-driven so it
# writes into dfly-vm's shared cache layout instead of go-synth's $VM_DIR.
#
# Usage:
#   fetch-dfly-image.sh <iso-path> <download-url> [sha256-url]
#
# <iso-path> is the final decompressed ISO (e.g. .../cache/dfly-6.4.2.iso); the
# bzip2 download lands at <iso-path>.bz2 and is decompressed in place. If a
# [sha256-url] is given (snapshot builds publish one), the compressed download is
# verified against it before decompression; a mismatch aborts.
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "Usage: $0 <iso-path> <download-url> [sha256-url]" >&2
    exit 1
fi

ISO_PATH="$1"
DOWNLOAD_URL="$2"
SHA256_URL="${3:-}"

mkdir -p "$(dirname "${ISO_PATH}")"

if [ -f "${ISO_PATH}" ]; then
    echo "✓ Installer ISO already cached: ${ISO_PATH}"
    echo "  Size: $(du -h "${ISO_PATH}" | cut -f1)"
    exit 0
fi

echo "📥 Downloading DragonFlyBSD installer ISO..."
echo "   URL:  ${DOWNLOAD_URL}"
echo "   Dest: ${ISO_PATH}"
echo "   This may take a few minutes (~300 MB compressed)"

if ! curl -L -o "${ISO_PATH}.bz2" "${DOWNLOAD_URL}"; then
    echo "❌ Download failed" >&2
    echo "   Check that the requested version exists at:" >&2
    echo "   https://mirror-master.dragonflybsd.org/iso-images/" >&2
    rm -f "${ISO_PATH}.bz2"
    exit 1
fi

# Verify the compressed download against the published checksum, if one was given.
# The .sha256 file is "<hash> <filename>"; we compare the hash field directly
# rather than via `sha256sum -c` so filename/spacing differences don't matter.
if [ -n "${SHA256_URL}" ]; then
    echo "🔐 Verifying SHA256..."
    expected="$(curl -fsSL --max-time 30 "${SHA256_URL}" | awk '{print $1}')"
    if [ -z "${expected}" ]; then
        echo "❌ Could not fetch checksum from ${SHA256_URL}" >&2
        rm -f "${ISO_PATH}.bz2"
        exit 1
    fi
    actual="$(sha256sum "${ISO_PATH}.bz2" | awk '{print $1}')"
    if [ "${expected}" != "${actual}" ]; then
        echo "❌ Checksum mismatch — corrupt or tampered download" >&2
        echo "   expected: ${expected}" >&2
        echo "   actual:   ${actual}" >&2
        rm -f "${ISO_PATH}.bz2"
        exit 1
    fi
    echo "✓ Checksum verified"
fi

echo "📦 Extracting image..."
if ! bunzip2 "${ISO_PATH}.bz2"; then
    echo "❌ Extraction failed" >&2
    rm -f "${ISO_PATH}" "${ISO_PATH}.bz2"
    exit 1
fi

echo "✓ Installer ISO ready: ${ISO_PATH}"
echo "  Size: $(du -h "${ISO_PATH}" | cut -f1)"
