#!/usr/bin/env bash
# Fetch + decompress a DragonFlyBSD installer ISO (host-side).
#
# Ported from go-synth fetch-dfly-image.sh, rewired to be argument-driven so it
# writes into dfly-vm's shared cache layout instead of go-synth's $VM_DIR.
#
# Usage:
#   fetch-dfly-image.sh <iso-path> <download-url>
#
# <iso-path> is the final decompressed ISO (e.g. .../cache/dfly-6.4.2.iso); the
# bzip2 download lands at <iso-path>.bz2 and is decompressed in place.
set -euo pipefail

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <iso-path> <download-url>" >&2
    exit 1
fi

ISO_PATH="$1"
DOWNLOAD_URL="$2"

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

echo "📦 Extracting image..."
if ! bunzip2 "${ISO_PATH}.bz2"; then
    echo "❌ Extraction failed" >&2
    rm -f "${ISO_PATH}" "${ISO_PATH}.bz2"
    exit 1
fi

echo "✓ Installer ISO ready: ${ISO_PATH}"
echo "  Size: $(du -h "${ISO_PATH}" | cut -f1)"
