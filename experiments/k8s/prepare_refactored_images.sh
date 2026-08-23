#!/usr/bin/env bash
# Build and import one consistent refactored RTACC image set on the ARM64 board.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HASH="$(git -C "$ROOT" rev-parse --short HEAD)"
ARCHIVE="/tmp/rtacc-refactored-${HASH}.tar"

cleanup_archive() {
    rm -f "$ARCHIVE"
}
trap cleanup_archive EXIT

"$ROOT/deployment/docker/build-images.sh" --arch arm64 --no-push
"$ROOT/phase-system/deployment/docker/build-images.sh" --arch arm64 --no-push

images=(
    "ghcr.io/snu-rtos/rtacc:${HASH}"
    "ghcr.io/snu-rtos/rtacc:logger-${HASH}"
    "ghcr.io/snu-rtos/rtacc:nri-${HASH}"
    "ghcr.io/snu-rtos/rtacc:phase-daemon-${HASH}"
)

docker image inspect "${images[@]}" >/dev/null
docker save -o "$ARCHIVE" "${images[@]}"
k3s ctr images import "$ARCHIVE"

installed="$(k3s ctr images list -q)"
for image in "${images[@]}"; do
    if ! grep -Fx "$image" <<< "$installed" >/dev/null; then
        echo "[ERROR] Imported image is missing from K3s containerd: $image" >&2
        exit 1
    fi
done

# Remove only the superseded middle-fault tags after the complete current set
# has been imported successfully. Historical result files remain untouched.
legacy_images=(
    "localhost/rtacc-final-task:8bc59e1-20260813"
    "localhost/rtacc-final-logger:8bc59e1-20260813"
)
for image in "${legacy_images[@]}"; do
    if grep -Fx "$image" <<< "$installed" >/dev/null; then
        k3s ctr images remove "$image"
    fi
done

echo "Refactored image set is ready for commit $HASH"
printf '  %s\n' "${images[@]}"
