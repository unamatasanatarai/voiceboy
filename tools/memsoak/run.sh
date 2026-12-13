#!/usr/bin/env bash
# Memory soak: builds tools/memsoak/MemSoak.swift against the app sources (optimised, like the release)
# and runs N dictations through the real transcriber, failing when memory keeps growing.
# Usage:
#   tools/memsoak/run.sh                                  # 40 dictations with asr4all-s
#   tools/memsoak/run.sh --models asr4all-s,asr4all-m     # alternate models: also tests unload/reload
#   tools/memsoak/run.sh --iterations 100 --max-slope-kb 128
#   tools/memsoak/run.sh --inject-leak-kb 1024            # self-check: must FAIL (proves the gate works)
# All options are passed to MemSoak; run with --help to list them. Needs the model installed locally.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "${script_dir}/../.." && pwd)"
cd "$project_dir"
source scripts/config.sh

out="build/memsoak"
bin="${out}/MemSoak"
mkdir -p "$out"

ort_dir="${project_dir}/deps/onnxruntime"
asr4all_obj="${project_dir}/build/asr4all_engine.o"
if [[ ! -f "$asr4all_obj" || Sources/Engine/asr4all_engine.cpp -nt "$asr4all_obj" || Sources/Engine/asr4all_engine.h -nt "$asr4all_obj" ]]; then
    clang++ -std=c++17 -O3 -mmacosx-version-min="${MIN_MACOS_VERSION}" \
        -I "${ort_dir}/include" -I Sources/Engine \
        -c Sources/Engine/asr4all_engine.cpp -o "$asr4all_obj"
fi

sources=()
while IFS= read -r file; do
    [[ "$file" == "Sources/App/Main.swift" ]] || sources+=("$file")
done < <(find Sources/App -type f -name "*.swift" | sort)
sources+=("tools/memsoak/MemSoak.swift")

stale=false
[[ -f "$bin" ]] || stale=true
for f in "${sources[@]}" "$asr4all_obj"; do
    [[ "$f" -nt "$bin" ]] && stale=true
done

if [[ "$stale" == "true" ]]; then
    printf '%s\n' "==> Building the memory soak (optimised, ~1-2 min)..."
    swiftc -sdk "$(xcrun --show-sdk-path)" \
        -target "$(uname -m)-apple-macos${MIN_MACOS_VERSION}" \
        -O -whole-module-optimization -suppress-warnings \
        -import-objc-header Sources/BridgingHeader.h \
        -I Sources/Engine -I "${ort_dir}/include" \
        -I deps/whisper.cpp/include -I deps/whisper.cpp/ggml/include \
        -Xlinker "$asr4all_obj" \
        -Xlinker "${project_dir}/deps/whisper.cpp/build-static/libwhisper_all.a" \
        -L "${ort_dir}/lib" -lonnxruntime -Xlinker -rpath -Xlinker "${ort_dir}/lib" -lc++ \
        -framework Accelerate -framework Metal -framework MetalKit -framework Foundation \
        -framework AVFoundation -framework Cocoa -framework Carbon \
        "${sources[@]}" -o "$bin"
fi

exec "$bin" --out "${out}/report.json" "$@"
