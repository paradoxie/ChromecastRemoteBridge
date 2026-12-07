#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

wheel="${1:?需要 MLX 0.25.2 macOS 14 arm64 wheel}"
output="${2:?需要输出 .metallib.gz 路径}"
work="$(mktemp -d -t qwen-metal)"
trap 'rm -rf "$work"' EXIT
unzip -p "$wheel" mlx/lib/mlx.metallib > "$work/mlx.metallib"
echo "a747e38aa7b7bb71cf5741bf2a3439558d380768a72fc87ec70e732a8960f781  $work/mlx.metallib" | shasum -a 256 -c --status

# 不同 GPU 和语音长度会选不同实现，按解码器运算保留整组变体。
xcrun metal-nm --just-symbol-name "$work/mlx.metallib" | awk '
    /copy(float32|float16|bfloat16|uint32|int32|bool_)(float32|float16|bfloat16|uint32|int32|bool_)$/ ||
    /_(Add|Multiply|Sigmoid)(float32|float16|bfloat16)/ ||
    /^rms|^rope|^sdpa_|^steel_attention|^argmax_|^fence/ ||
    /_gs_64_b_4($|_)/ { print "--keep-symbol=" $0 }
' > "$work/kernels"
test "$(wc -l < "$work/kernels" | tr -d ' ')" = 834
xcrun metal-objcopy @"$work/kernels" "$work/mlx.metallib" "$work/dictation.metallib"
gzip -nc9 "$work/dictation.metallib" > "$work/dictation.gz"
install -m 644 "$work/dictation.gz" "$output"
