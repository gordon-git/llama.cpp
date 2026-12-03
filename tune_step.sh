#!/usr/bin/env bash
# tune_step.sh - build llama.cpp (Vulkan) and benchmark pp512/pp2048 on the
# AMD Radeon Pro VII (Vega 20, /dev/dri/renderD128) inside a podman container.
#
# Exit codes:
#   0  build + bench OK, result >= best (best file updated)
#   1  build or bench failure
#   2  regression vs best (revert the change with: git checkout -- .)
#
# Env overrides: TUNE_REPS, TUNE_IMAGE, TUNE_RENDER, TUNE_MODEL, TUNE_TOL, TUNE_SKIP_BUILD=1
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${TUNE_IMAGE:-localhost/llama-tuner-vega20:latest}"
RENDER="${TUNE_RENDER:-/dev/dri/renderD128}"          # PCI 06:00.0 = Vega 20
MODEL_HOST="${TUNE_MODEL:-$HOME/models/Qwen3.8-27B-GSQ-RCO-IQ3_XXS-mtp.gguf}"
BUILD_DIR="build-tune"
STATE_DIR="$REPO/.tune_state"
BEST="$STATE_DIR/best.json"
REPS="${TUNE_REPS:-3}"
TOL="${TUNE_TOL:-0.995}"                                # 0.5% noise tolerance
MODEL_CTR="/models/$(basename "$MODEL_HOST")"
RESULTS_LOG="$STATE_DIR/results.log"

mkdir -p "$STATE_DIR"

# Build image if missing
if ! podman image exists "$IMAGE"; then
    echo "== Building tuner image $IMAGE =="
    CTX=$(mktemp -d)
    podman build -q -t "$IMAGE" -f "$REPO/Containerfile.tuner" "$CTX" || { echo "IMAGE BUILD FAILED"; exit 1; }
    rmdir "$CTX"
fi

# 1. Incremental build
if [[ "${TUNE_SKIP_BUILD:-0}" != "1" ]]; then
    echo "== [1/3] Building llama-bench =="
    if ! podman run --rm --security-opt label=disable \
        -v "$REPO:/src" -w /src "$IMAGE" \
        bash -c "cmake -B $BUILD_DIR -G Ninja \
            -DGGML_VULKAN=ON -DBUILD_SHARED_LIBS=ON \
            -DLLAMA_BUILD_TESTS=ON -DLLAMA_BUILD_EXAMPLES=OFF \
            -DCMAKE_BUILD_TYPE=Release > $BUILD_DIR.cmake.log 2>&1 || { tail -30 $BUILD_DIR.cmake.log; exit 1; }
            cmake --build $BUILD_DIR --target llama-bench -j \$(nproc)"; then
        echo "RESULT: BUILD FAILED"
        exit 1
    fi
fi

# 2. Benchmark (only Vega 20 is visible inside the container)
# Vega 20 ramps sclk/mclk under sustained load, so discard a warmup pass first.
echo "== [2/3] Warming up and benchmarking pp512/pp2048 (reps=$REPS) =="
podman run --rm --security-opt label=disable \
    --device "$RENDER" \
    -v "$REPO:/src" -v "$(dirname "$MODEL_HOST"):/models:ro" \
    -w /src "$IMAGE" \
    ./$BUILD_DIR/bin/llama-bench -m "$MODEL_CTR" -p 2048 -n 0 -r 2 \
    > "$STATE_DIR/warmup.log" 2>&1 || true

CSV_FILE="$STATE_DIR/last_bench.csv"
if ! podman run --rm --security-opt label=disable \
    --device "$RENDER" \
    -v "$REPO:/src" -v "$(dirname "$MODEL_HOST"):/models:ro" \
    -w /src "$IMAGE" \
    ./$BUILD_DIR/bin/llama-bench -m "$MODEL_CTR" -p 512,2048 -n 0 -r "$REPS" -o csv \
    > "$CSV_FILE" 2>"$STATE_DIR/last_bench.err"; then
    echo "RESULT: BENCH FAILED"
    tail -20 "$STATE_DIR/last_bench.err" || true
    exit 1
fi

# CSV columns: find n_prompt/avg_ts via header (gawk FPAT handles quoted fields)
get_ts() {
    gawk -v want="$1" 'BEGIN { FPAT = "([^,]*)|(\"[^\"]*\")" }
        NR==1 { for (i=1; i<=NF; i++) { gsub(/"/, "", $i); if ($i=="n_prompt") pi=i; if ($i=="avg_ts") ti=i } next }
        { p=$pi; v=$ti; gsub(/"/, "", p); gsub(/"/, "", v); if (p==want) out=v }
        END { print out+0 }' "$CSV_FILE"
}
PP512=$(get_ts 512)
PP2048=$(get_ts 2048)

if [[ "$PP512" == "0" || "$PP2048" == "0" ]]; then
    echo "RESULT: BENCH OUTPUT UNPARSEABLE"
    cat "$CSV_FILE"
    exit 1
fi

# 3. Compare against best
echo "== [3/3] Result =="
if [[ ! -f "$BEST" ]]; then
    printf '{"pp512": %s, "pp2048": %s}\n' "$PP512" "$PP2048" > "$BEST"
    echo "pp512:  $PP512 t/s"
    echo "pp2048: $PP2048 t/s"
    echo "$(date -Is) BASELINE pp512=$PP512 pp2048=$PP2048" >> "$RESULTS_LOG"
    echo "RESULT: BASELINE recorded"
    exit 0
fi

BEST512=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pp512"])' "$BEST")
BEST2048=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pp2048"])' "$BEST")

VERDICT=$(awk -v a="$PP512" -v b="$PP2048" -v ba="$BEST512" -v bb="$BEST2048" -v tol="$TOL" 'BEGIN {
    if (a + 0 == 0 || b + 0 == 0) { print "FAIL"; exit }
    if (a >= ba * tol && b >= bb * tol && (a + b) > (ba + bb)) print "PASS"
    else print "FAIL"
}')

awk -v a="$PP512" -v b="$PP2048" -v ba="$BEST512" -v bb="$BEST2048" 'BEGIN {
    printf "pp512:  %10.2f t/s  (best %10.2f, %+6.2f%%)\n", a, ba, 100*(a/ba-1)
    printf "pp2048: %10.2f t/s  (best %10.2f, %+6.2f%%)\n", b, bb, 100*(b/bb-1)
}'

if [[ "$VERDICT" == "PASS" ]]; then
    printf '{"pp512": %s, "pp2048": %s}\n' "$PP512" "$PP2048" > "$BEST"
    echo "$(date -Is) PASS pp512=$PP512 pp2048=$PP2048 (prev pp512=$BEST512 pp2048=$BEST2048)" >> "$RESULTS_LOG"
    echo "RESULT: PASS - faster than best, commit this state"
    exit 0
else
    echo "$(date -Is) FAIL pp512=$PP512 pp2048=$PP2048 (best pp512=$BEST512 pp2048=$BEST2048)" >> "$RESULTS_LOG"
    echo "RESULT: FAIL - regression or no gain, revert with: git checkout -- ."
    exit 2
fi
