#!/bin/zsh
# Compiles MLX's Apple Silicon Metal shader library (mlx.metallib) from the resolved mlx-swift checkout.
# Usage: scripts/build-mlx-metallib.sh <output_metallib_path>
#
# Caches the compiled metallib in .build/mlx-metallib-cache/ keyed by a SHA-256 content hash of the
# shader sources, headers, Metal compiler version, and deployment target so unchanged rebuilds hit cache.
set -euo pipefail
setopt null_glob

if (( $# != 1 )); then
    echo "Usage: $0 <output_metallib_path>" >&2
    exit 2
fi

CALLER_PWD="$PWD"
RAW_OUTPUT="$1"
if [[ "$RAW_OUTPUT" == /* ]]; then
    OUTPUT_PATH="$RAW_OUTPUT"
else
    OUTPUT_PATH="$CALLER_PWD/$RAW_OUTPUT"
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE_DIR="$REPO_ROOT/.build/mlx-metallib-cache"

# 1. Verify Apple Metal Toolchain is installed and capture its version for the cache key.
if ! METAL_VERSION_RAW="$(xcrun -sdk macosx metal --version 2>&1)"; then
    cat >&2 <<EOF
error: Apple Metal Toolchain is missing or cannot be invoked via \`xcrun -sdk macosx metal\`.
Install it once with:
  xcodebuild -downloadComponent MetalToolchain

xcrun output:
$METAL_VERSION_RAW
EOF
    exit 1
fi

# 2. Locate the mlx-swift checkout (.build/checkouts/mlx-swift or DerivedData checkouts).
find_mlx_swift_dir() {
    if [[ -n "${MLX_SWIFT_DIR:-}" && -d "$MLX_SWIFT_DIR/Source/Cmlx" ]]; then
        print -r -- "$MLX_SWIFT_DIR"
        return 0
    fi

    if [[ -d "$REPO_ROOT/.build/checkouts/mlx-swift/Source/Cmlx" ]]; then
        print -r -- "$REPO_ROOT/.build/checkouts/mlx-swift"
        return 0
    fi

    local -a candidates=()
    candidates+=(
        "$REPO_ROOT"/.build/*/SourcePackages/checkouts/mlx-swift(N/)
        "$HOME"/Library/Developer/Xcode/DerivedData/*/SourcePackages/checkouts/mlx-swift(N/)
    )
    local best=""
    local dir
    for dir in "${candidates[@]}"; do
        if [[ -d "$dir/Source/Cmlx" ]]; then
            if [[ -z "$best" || "$dir" -nt "$best" ]]; then
                best="$dir"
            fi
        fi
    done
    if [[ -n "$best" ]]; then
        print -r -- "$best"
        return 0
    fi
    return 1
}

if ! MLX_SWIFT_DIR="$(find_mlx_swift_dir)"; then
    cat >&2 <<EOF
error: Could not locate mlx-swift checkout (checked .build/checkouts/mlx-swift and DerivedData/SourcePackages/checkouts/mlx-swift).
Run \`swift package resolve\` or \`swift build\` first, or set MLX_SWIFT_DIR.
EOF
    exit 1
fi

CMLX_DIR="$MLX_SWIFT_DIR/Source/Cmlx"
MLX_ROOT="$CMLX_DIR/mlx"
MLX_GEN_METAL="$CMLX_DIR/mlx-generated/metal"
MLX_KERNELS_DIR="$MLX_ROOT/mlx/backend/metal/kernels"

# 3. Determine macOS deployment target (matches Superdive Info.plist / Package.swift).
if [[ -n "${MACOSX_DEPLOYMENT_TARGET:-}" ]]; then
    DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET"
elif [[ -f "$REPO_ROOT/Sources/Superdive/Info.plist" ]]; then
    DEPLOYMENT_TARGET="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$REPO_ROOT/Sources/Superdive/Info.plist" 2>/dev/null || echo "26.0")"
else
    DEPLOYMENT_TARGET="26.0"
fi
TARGET_MAJOR="${DEPLOYMENT_TARGET%%.*}"

# 4. Collect the exact MLX Metal kernel sources used by SwiftPM's Cmlx (JIT mode).
#    mlx-swift pre-generates all non-JIT default-library kernels under Source/Cmlx/mlx-generated/metal/.
#    Upstream MLX CMakeLists.txt also builds fence.metal whenever Metal >= 3.2 (macOS >= 15.0).
typeset -a METAL_SOURCES=()
typeset -a HASH_FILES=()

if [[ -d "$MLX_GEN_METAL" ]]; then
    while IFS= read -r rel; do
        METAL_SOURCES+=("$MLX_GEN_METAL/$rel")
    done < <(cd "$MLX_GEN_METAL" && find . -type f -name '*.metal' | sed 's|^\./||' | LC_ALL=C sort)

    while IFS= read -r rel; do
        HASH_FILES+=("mlx-generated/metal/$rel")
    done < <(cd "$MLX_GEN_METAL" && find . -type f \( -name '*.metal' -o -name '*.h' \) | sed 's|^\./||' | LC_ALL=C sort)

    if (( TARGET_MAJOR >= 15 )) && [[ -f "$MLX_KERNELS_DIR/fence.metal" && ! -f "$MLX_GEN_METAL/fence.metal" ]]; then
        METAL_SOURCES+=("$MLX_KERNELS_DIR/fence.metal")
        HASH_FILES+=("mlx/mlx/backend/metal/kernels/fence.metal")
    fi
elif [[ -d "$MLX_KERNELS_DIR" ]]; then
    # Fallback if an mlx-swift checkout omits mlx-generated/metal: compile the core non-JIT kernels from CMakeLists.txt.
    typeset -a fallback_kernels=(
        arg_reduce.metal
        conv.metal
        dot.metal
        gather_mm_offsets.metal
        layer_norm.metal
        random.metal
        rms_norm.metal
        rope.metal
        scaled_dot_product_attention.metal
        scaled_dot_product_attention_vjp.metal
        gated_delta_update.metal
        gated_delta_update_vjp.metal
        searchsorted.metal
        steel/attn/kernels/steel_attention.metal
    )
    if (( TARGET_MAJOR >= 15 )); then
        fallback_kernels+=(fence.metal)
    fi
    for k in "${fallback_kernels[@]}"; do
        [[ -f "$MLX_KERNELS_DIR/$k" ]] && METAL_SOURCES+=("$MLX_KERNELS_DIR/$k")
    done
    while IFS= read -r rel; do
        HASH_FILES+=("mlx/mlx/backend/metal/kernels/$rel")
    done < <(cd "$MLX_KERNELS_DIR" && find . -type f \( -name '*.metal' -o -name '*.h' \) | sed 's|^\./||' | LC_ALL=C sort)
else
    echo "error: Neither $MLX_GEN_METAL nor $MLX_KERNELS_DIR exists." >&2
    exit 1
fi

if (( ${#METAL_SOURCES[@]} == 0 )); then
    echo "error: No .metal shader sources found under $CMLX_DIR." >&2
    exit 1
fi

# 5. Compute deterministic cache key from compiler version, flags, deployment target, and shader sources.
METAL_FLAGS_SIG="-x metal -Wall -Wextra -fno-fast-math -Wno-c++17-extensions -Wno-c++20-extensions -Wmetal-addr-spaces -mmacosx-version-min=$DEPLOYMENT_TARGET"
CACHE_KEY="$({
    print -r -- "format=v1"
    print -r -- "flags=$METAL_FLAGS_SIG"
    print -r -- "metal_version=$METAL_VERSION_RAW"
    (cd "$CMLX_DIR" && shasum -a 256 -- "${HASH_FILES[@]}")
} | shasum -a 256 | awk '{print $1}')"

CACHE_FILE="$CACHE_DIR/mlx-${CACHE_KEY}.metallib"

install_output() {
    local src="$1"
    local dst="$2"
    local dst_dir
    dst_dir="$(dirname "$dst")"
    mkdir -p "$dst_dir"
    if [[ "$src" == "$dst" ]]; then
        return 0
    fi
    local tmp="$dst_dir/.tmp-$(basename "$dst")-$$"
    cp -f "$src" "$tmp"
    mv -f "$tmp" "$dst"
}

if [[ -s "$CACHE_FILE" ]]; then
    install_output "$CACHE_FILE" "$OUTPUT_PATH"
    echo "mlx.metallib cache hit ($CACHE_KEY[1,12]) -> $OUTPUT_PATH"
    exit 0
fi

# 6. Cache miss: verify metallib linker is available, then compile all .metal shaders in parallel.
if ! METALLIB_TOOL_ERR="$(xcrun -sdk macosx --find metallib 2>&1)"; then
    cat >&2 <<EOF
error: Apple Metal Toolchain linker (\`metallib\`) is missing.
Install it once with:
  xcodebuild -downloadComponent MetalToolchain

xcrun output:
$METALLIB_TOOL_ERR
EOF
    exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
echo "Compiling ${#METAL_SOURCES[@]} MLX Metal shaders (macOS $DEPLOYMENT_TARGET, -P $JOBS)..."

printf '%s\0' "${METAL_SOURCES[@]}" | xargs -0 -n 1 -P "$JOBS" \
    env \
        WORK_DIR="$WORK_DIR" \
        MLX_GEN_METAL="$MLX_GEN_METAL" \
        MLX_KERNELS_DIR="$MLX_KERNELS_DIR" \
        MLX_ROOT="$MLX_ROOT" \
        DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    zsh -c '
        set -euo pipefail
        src="$1"
        if [[ "$src" == "$MLX_GEN_METAL/"* ]]; then
            rel="${src#"$MLX_GEN_METAL"/}"
        elif [[ "$src" == "$MLX_KERNELS_DIR/"* ]]; then
            rel="${src#"$MLX_KERNELS_DIR"/}"
        else
            rel="$(basename "$src")"
        fi
        stem="${rel%.metal}"
        out="$WORK_DIR/${stem//\//__}.air"
        typeset -a inc_args=(-I"$MLX_ROOT")
        if [[ -d "$MLX_GEN_METAL" ]]; then
            inc_args=(-I"$MLX_GEN_METAL" "${inc_args[@]}")
        fi
        xcrun -sdk macosx metal \
            -x metal \
            -Wall \
            -Wextra \
            -fno-fast-math \
            -Wno-c++17-extensions \
            -Wno-c++20-extensions \
            -Wmetal-addr-spaces \
            -mmacosx-version-min="$DEPLOYMENT_TARGET" \
            "${inc_args[@]}" \
            -c "$src" \
            -o "$out"
    ' _

typeset -a AIR_FILES=("$WORK_DIR"/*.air(N))
if (( ${#AIR_FILES[@]} != ${#METAL_SOURCES[@]} )); then
    echo "error: Expected ${#METAL_SOURCES[@]} compiled .air objects, got ${#AIR_FILES[@]}." >&2
    exit 1
fi

TMP_METALLIB="$WORK_DIR/mlx.metallib"
xcrun -sdk macosx metallib "${AIR_FILES[@]}" -o "$TMP_METALLIB"

if [[ ! -s "$TMP_METALLIB" ]]; then
    echo "error: metallib linker produced an empty library." >&2
    exit 1
fi

mkdir -p "$CACHE_DIR"
CACHE_TMP="$CACHE_DIR/.tmp-mlx-${CACHE_KEY}-$$.metallib"
cp -f "$TMP_METALLIB" "$CACHE_TMP"
mv -f "$CACHE_TMP" "$CACHE_FILE"

install_output "$CACHE_FILE" "$OUTPUT_PATH"
echo "Built mlx.metallib ($CACHE_KEY[1,12], $(stat -f%z "$OUTPUT_PATH") bytes) -> $OUTPUT_PATH"
