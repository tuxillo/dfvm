#!/usr/bin/env bash
# Fetch + decompress a DragonFlyBSD installer ISO (host-side).
#
# Ported from go-synth fetch-dfly-image.sh, rewired to be argument-driven so it
# writes into dfvm's shared cache layout instead of go-synth's $VM_DIR.
#
# Usage:
#   fetch-dfly-image.sh <iso-path> <download-url> <checksum-url> [required|optional]
#
# <iso-path> is the final decompressed ISO (e.g. .../cache/dfly-6.4.2.iso); the
# bzip2 download lands at <iso-path>.bz2 and is decompressed in place. The
# compressed download is verified before decompression; a mismatch aborts.
# <checksum-url> is either the ISO's own .sha256 file (snapshots publish one) or a
# list of "MD5 (<file>) = <hash>" lines (releases). If it has no checksum for the
# ISO, that is an error, or only a warning with "optional".
set -euo pipefail

# shellcheck source=lib/host.sh
source "$(dirname "${BASH_SOURCE[0]}")/../host.sh"

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
    echo "Usage: $0 <iso-path> <download-url> <checksum-url> [required|optional]" >&2
    exit 1
fi

ISO_PATH="$1"
DOWNLOAD_URL="$2"
CHECKSUM_URL="$3"
CHECKSUM_MODE="${4:-required}"

mkdir -p "$(dirname "${ISO_PATH}")"

if [ -f "${ISO_PATH}" ]; then
    echo "✓ Installer ISO already cached: ${ISO_PATH}"
    echo "  Size: $(du -h "${ISO_PATH}" | cut -f1)"
    exit 0
fi

# Look the checksum up first, so a problem with it shows before a long download.
sums="$(curl -fsSL --max-time 30 "${CHECKSUM_URL}")" || sums=""
case "${CHECKSUM_URL}" in
    *.sha256) expected="$(awk 'NR == 1 { print $1 }' <<< "${sums}")" ;;
    *)        expected="$(awk -v f="(${DOWNLOAD_URL##*/})" \
                  '$1 == "MD5" && $2 == f { print $4; exit }' <<< "${sums}")" ;;
esac
case "${#expected}" in
    64) hash=sha256 ;;
    32) hash=md5 ;;
    *)  hash="" ;;
esac
if [ -z "${hash}" ]; then
    if [ "${CHECKSUM_MODE}" != "optional" ]; then
        echo "❌ No checksum for ${DOWNLOAD_URL##*/} at ${CHECKSUM_URL}" >&2
        echo "   Check that the requested version exists, and that the server is reachable." >&2
        exit 1
    fi
    echo "⚠️  No checksum for ${DOWNLOAD_URL##*/} at ${CHECKSUM_URL};" >&2
    echo "   the download will not be verified" >&2
fi

echo "📥 Downloading DragonFlyBSD installer ISO..."
echo "   URL:  ${DOWNLOAD_URL}"
echo "   Dest: ${ISO_PATH}"
echo "   This may take a few minutes (~300 MB compressed)"

if ! curl -fL -o "${ISO_PATH}.bz2" "${DOWNLOAD_URL}"; then
    echo "❌ Download failed" >&2
    echo "   Check that the requested version exists at:" >&2
    echo "   https://mirror-master.dragonflybsd.org/iso-images/" >&2
    rm -f "${ISO_PATH}.bz2"
    exit 1
fi

if [ -n "${hash}" ]; then
    echo "🔐 Verifying checksum (${hash})..."
    actual="$(dfvm_hash "${hash}" < "${ISO_PATH}.bz2")"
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
