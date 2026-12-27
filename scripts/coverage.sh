#!/usr/bin/env bash
# Builds the Swift test suite with code coverage, runs it and reports function / line coverage of Sources/App.
# Usage: scripts/coverage.sh [--check]   (--check: fail unless every function is covered)
#        make coverage
# Output (build/coverage/):
#   export.json    llvm-cov export, input for the global `crap` CLI and tools/mutation
#   report.txt     per-file coverage table
#   uncovered.txt  functions and closures never called
# Exits non-zero when the tests fail, but only after all report files are written.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "${script_dir}/.." && pwd)"
cd "$project_dir"

source "${script_dir}/config.sh"

check=false
[[ "${1:-}" == "--check" ]] && check=true

out="build/coverage"
rm -rf "$out"
mkdir -p "$out"

sources=()
while IFS= read -r file; do
    [[ "$file" == "Sources/App/Main.swift" ]] || sources+=("$file")
done < <(find Sources/App -type f -name "*.swift" | sort)
tests=()
while IFS= read -r file; do
    tests+=("$file")
done < <(find Tests -type f -name "*.swift" | sort)

whisper_lib="${project_dir}/deps/whisper.cpp/build-static/libwhisper_all.a"
ort_dir="${project_dir}/deps/onnxruntime"
asr4all_obj="${project_dir}/build/asr4all_engine.o"

if [[ ! -f "$asr4all_obj" || Sources/Engine/asr4all_engine.cpp -nt "$asr4all_obj" || Sources/Engine/asr4all_engine.h -nt "$asr4all_obj" ]]; then
    clang++ -std=c++17 -O3 -mmacosx-version-min="${MIN_MACOS_VERSION}" \
        -I "${ort_dir}/include" \
        -I Sources/Engine \
        -c Sources/Engine/asr4all_engine.cpp \
        -o "$asr4all_obj"
fi

printf '%s\n' "==> Compiling the test suite with coverage instrumentation..."
# -Onone: optimised builds inline and merge code, which makes per-function coverage unreliable.
swiftc -sdk "$(xcrun --show-sdk-path)" \
    -target "$(uname -m)-apple-macos${MIN_MACOS_VERSION}" \
    -Onone \
    -profile-generate -profile-coverage-mapping \
    -import-objc-header Sources/BridgingHeader.h \
    -I Sources/Engine \
    -I "${ort_dir}/include" \
    -I deps/whisper.cpp/include \
    -I deps/whisper.cpp/ggml/include \
    -Xlinker "$asr4all_obj" \
    -Xlinker "$whisper_lib" \
    -L "${ort_dir}/lib" \
    -lonnxruntime \
    -Xlinker -rpath -Xlinker "${ort_dir}/lib" \
    -lc++ \
    -framework Accelerate \
    -framework Metal \
    -framework MetalKit \
    -framework Foundation \
    -framework AVFoundation \
    -framework Cocoa \
    -framework Carbon \
    "${sources[@]}" "${tests[@]}" \
    -o "$out/VoiceBoyTests"

printf '%s\n' "==> Running the test suite..."
status=0
LLVM_PROFILE_FILE="$out/tests-%p.profraw" "$out/VoiceBoyTests" >"$out/tests.log" 2>&1 || status=$?
grep -E "Test Summary|passed, .* failed" "$out/tests.log" || true
xcrun llvm-profdata merge -sparse "$out"/tests-*.profraw -o "$out/tests.profdata"

ignore='Tests/|/usr/|\.build/|deps/'
xcrun llvm-cov report "$out/VoiceBoyTests" -instr-profile "$out/tests.profdata" \
    -ignore-filename-regex="$ignore" "${sources[@]}" >"$out/report.txt"
xcrun llvm-cov export "$out/VoiceBoyTests" -instr-profile "$out/tests.profdata" -format=text \
    -ignore-filename-regex="$ignore" -skip-expansions "${sources[@]}" >"$out/export.json"

# Every function with an execution count of 0, demangled, with its file and line.
python3 - "$out/export.json" "$project_dir" >"$out/uncovered.txt" <<'PY'
import json, sys, subprocess
data = json.load(open(sys.argv[1]))
root = sys.argv[2] + "/"
rows = []
for f in data["data"][0]["functions"]:
    if f["count"] == 0 and f["filenames"]:
        path = f["filenames"][0].replace(root, "")
        if path.startswith("Sources/App/"):
            rows.append((path, f["regions"][0][0], f["name"]))
names = subprocess.run(["xcrun", "swift-demangle", "--simplified", "--compact"], input="\n".join(r[2] for r in rows),
                       capture_output=True, text=True).stdout.splitlines() if rows else []
# Implicit closures (right-hand side of ??, && and ||) are branch coverage, not hand-written functions.
implicit = open(sys.argv[1].replace("export.json", "uncovered-implicit.txt"), "w")
for (path, line, _), name in sorted(zip(rows, names)):
    text = f"{path}:{line}  {name}"
    print(text, file=implicit if "implicit closure" in name else sys.stdout)
PY

printf '\n'
grep -E "^TOTAL" "$out/report.txt" || true
uncovered=$(grep -c . "$out/uncovered.txt" || true)
implicit=$(grep -c . "$out/uncovered-implicit.txt" || true)
printf '%s\n' "Functions and closures never called: ${uncovered}  (list: ${out}/uncovered.txt)"
printf '%s\n' "Short-circuit branches (??, &&, ||) never taken: ${implicit}  (informational: ${out}/uncovered-implicit.txt)"

if [[ "$status" -ne 0 ]]; then
    printf '%s\n' "Error: tests failed (status ${status}); full log: ${out}/tests.log" >&2
    exit "$status"
fi
if $check && [[ "$uncovered" -ne 0 ]]; then
    printf '%s\n' "Error: ${uncovered} function(s) are not covered by tests." >&2
    exit 1
fi
