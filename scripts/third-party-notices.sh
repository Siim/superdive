#!/bin/zsh
# Rebuilds THIRD-PARTY-NOTICES.txt from the licenses of the packages inside Superdive.app. Run it after changing a
# dependency (needs `swift package resolve`).
set -euo pipefail
cd "$(dirname "$0")/.."
C=.build/checkouts
OUT=THIRD-PARTY-NOTICES.txt
CMLX="$C/mlx-swift/Source/Cmlx"

{
    echo "Superdive includes the open-source software below. Superdive itself is under the MIT License (LICENSE)."
    one() { # name, url, files...
        printf '\n\n================================================================================\n%s\n%s\n================================================================================\n\n' "$1" "$2"
        shift 2
        for file in "$@"; do cat "$file"; echo; done
    }
    one "Sparkle" https://github.com/sparkle-project/Sparkle .build/artifacts/sparkle/Sparkle/LICENSE
    one "sherpa-onnx" https://github.com/k2-fsa/sherpa-onnx "$C/sherpa-onnx/LICENSE"
    one "ONNX Runtime" https://github.com/microsoft/onnxruntime scripts/licenses/onnxruntime.txt
    one "MLX Swift" https://github.com/ml-explore/mlx-swift "$C/mlx-swift/LICENSE" "$C/mlx-swift/ACKNOWLEDGMENTS.md"
    one "MLX" https://github.com/ml-explore/mlx "$CMLX/mlx/LICENSE" "$CMLX/mlx/ACKNOWLEDGMENTS.md"
    one "MLX C" https://github.com/ml-explore/mlx-c "$CMLX/mlx-c/LICENSE"
    one "metal-cpp" https://developer.apple.com/metal/cpp/ "$CMLX/metal-cpp/LICENSE.txt"
    one "{fmt}" https://github.com/fmtlib/fmt "$CMLX/fmt/LICENSE"
    one "JSON for Modern C++" https://github.com/nlohmann/json "$CMLX/json/LICENSE.MIT"
    one "MLX Swift LM" https://github.com/ml-explore/mlx-swift-lm "$C/mlx-swift-lm/LICENSE" "$C/mlx-swift-lm/ACKNOWLEDGMENTS.md"
    one "swift-huggingface" https://github.com/huggingface/swift-huggingface "$C/swift-huggingface/LICENSE"
    one "swift-transformers" https://github.com/huggingface/swift-transformers "$C/swift-transformers/LICENSE"
    one "swift-jinja" https://github.com/huggingface/swift-jinja "$C/swift-jinja/LICENSE"
    one "EventSource" https://github.com/mattt/EventSource "$C/EventSource/LICENSE.md"
    one "yyjson" https://github.com/ibireme/yyjson "$C/yyjson/LICENSE"
    one "Swift Collections" https://github.com/apple/swift-collections "$C/swift-collections/LICENSE.txt"
    one "Swift Numerics" https://github.com/apple/swift-numerics "$C/swift-numerics/LICENSE.txt"
    one "Swift Crypto" https://github.com/apple/swift-crypto "$C/swift-crypto/NOTICE.txt" "$C/swift-crypto/LICENSE.txt"
    one "SwiftASN1" https://github.com/apple/swift-asn1 "$C/swift-asn1/NOTICE.txt" "$C/swift-asn1/LICENSE.txt"
} > "$OUT"
echo "Wrote $OUT ($(wc -l < "$OUT" | tr -d ' ') lines)"
