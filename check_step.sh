#!/usr/bin/env bash
# check_step.sh - numerical correctness check on the Vega 20 via test-backend-ops.
# Builds test-backend-ops (incremental) and runs eval for the ops relevant to
# prefill: MUL_MAT (quantized matmul incl. IQ3_XXS) and FLASH_ATTN.
#
# Usage: ./check_step.sh [extra test-backend-ops args...]
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${TUNE_IMAGE:-localhost/llama-tuner-vega20:latest}"
RENDER="${TUNE_RENDER:-/dev/dri/renderD128}"
BUILD_DIR="build-tune"

echo "== Building test-backend-ops =="
podman run --rm --security-opt label=disable \
    -v "$REPO:/src" -w /src "$IMAGE" \
    bash -c "cmake --build $BUILD_DIR --target test-backend-ops -j \$(nproc)"

echo "== Running correctness tests (Vulkan0 = Vega 20) =="
podman run --rm --security-opt label=disable \
    --device "$RENDER" \
    -v "$REPO:/src" -w /src "$IMAGE" \
    ./$BUILD_DIR/bin/test-backend-ops eval -b Vulkan0 "$@"
