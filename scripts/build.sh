#!/usr/bin/env bash

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "${script_dir}/.." && pwd)"
cd "$project_dir"

source "${script_dir}/config.sh"

cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/$(printf '%s' "$APP_NAME" | tr '[:upper:]' '[:lower:]')"
mkdir -p "$cache_dir"

sdk_file="${cache_dir}/sdk_path.tmp"
xcrun --show-sdk-path >"$sdk_file" 2>/dev/null
if [[ ! -s "$sdk_file" ]]; then
    rm -f "$sdk_file"
    printf '%s\n' "Error: Failed to obtain SDK path from xcrun" >&2
    exit 1
fi
IFS= read -r sdk_path <"$sdk_file"
rm -f "$sdk_file"

# Ensure whisper.cpp submodule is initialized and checked out
if [[ ! -f "${project_dir}/deps/whisper.cpp/CMakeLists.txt" ]]; then
    printf '%s\n' "==> Initializing whisper.cpp dependency submodule..."
    git -C "${project_dir}" submodule update --init --recursive
fi

# Ensure the whisper static library is ready: one build per architecture, merged with lipo.
# CPU features are pinned (GGML_NATIVE=OFF) so the binary never depends on the build machine's CPU:
#   arm64  -> Apple M1 baseline (armv8.4-a + dotprod + fp16)
#   x86_64 -> AVX2/FMA/F16C (every Intel Mac supported by macOS 12 except the 2013 Mac Pro)
# ggml enables Accelerate's "new LAPACK" interface, whose symbols (cblas_sgemm$NEWLAPACK$ILP64) exist only
# on macOS 13.3+, so the app would not even launch on macOS 12. -U (placed after CMake's -D) switches ggml back
# to the classic cblas interface, which it only uses for cblas_sgemm with plain int arguments.
classic_blas="-UACCELERATE_NEW_LAPACK -UACCELERATE_LAPACK_ILP64"
whisper_src="${project_dir}/deps/whisper.cpp"
whisper_out="${whisper_src}/build-static"
whisper_lib="${whisper_out}/libwhisper_all.a"
whisper_stamp="${whisper_out}/.voiceboy-config"
whisper_config="v3 archs=${ARCHS} minos=${MIN_MACOS_VERSION}"
stamp_content=""
[[ -f "$whisper_stamp" ]] && stamp_content="$(cat "$whisper_stamp")"
if [[ ! -f "$whisper_lib" || "$stamp_content" != "$whisper_config" ]]; then
    printf '%s\n' "==> Building static whisper library (${whisper_config})..."
    arch_libs=()
    for arch in $ARCHS; do
        arch_dir="${whisper_src}/build-static-${arch}"
        if [[ "$arch" == "arm64" ]]; then
            cpu_flags=(-DGGML_CPU_ARM_ARCH=armv8.4-a+dotprod+fp16)
        else
            cpu_flags=(-DGGML_AVX=ON -DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON)
        fi
        rm -rf "$arch_dir"
        cmake -S "$whisper_src" -B "$arch_dir" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_OSX_ARCHITECTURES="$arch" \
            -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_MACOS_VERSION" \
            -DCMAKE_C_FLAGS="$classic_blas" \
            -DCMAKE_CXX_FLAGS="$classic_blas" \
            -DBUILD_SHARED_LIBS=OFF \
            -DWHISPER_BUILD_EXAMPLES=OFF \
            -DWHISPER_BUILD_TESTS=OFF \
            -DWHISPER_BUILD_SERVER=OFF \
            -DGGML_METAL=OFF \
            -DGGML_BLAS_DEFAULT=ON \
            -DGGML_NATIVE=OFF \
            "${cpu_flags[@]}" >/dev/null
        cmake --build "$arch_dir" --config Release -j "$(sysctl -n hw.ncpu 2>/dev/null || echo 4)" >/dev/null
        libtool -static -o "${arch_dir}/libwhisper_all.a" \
            "${arch_dir}/src/libwhisper.a" \
            "${arch_dir}/src/libparakeet.a" \
            "${arch_dir}/ggml/src/libggml.a" \
            "${arch_dir}/ggml/src/libggml-base.a" \
            "${arch_dir}/ggml/src/libggml-cpu.a" \
            "${arch_dir}/ggml/src/ggml-blas/libggml-blas.a"
        arch_libs+=("${arch_dir}/libwhisper_all.a")
    done
    rm -rf "$whisper_out"
    mkdir -p "$whisper_out"
    lipo -create "${arch_libs[@]}" -output "$whisper_lib"
    printf '%s\n' "$whisper_config" >"$whisper_stamp"
fi

# Ensure ONNX Runtime (macOS universal2, minOS 11.0+) is ready for ASR4ALL models
ort_dir="${project_dir}/deps/onnxruntime"
ort_version="1.19.2"
ort_sha256="b0289ddbc32f76e5d385abc7b74cc7c2c51cdf2285b7d118bf9d71206e5aee3a"
ort_header="${ort_dir}/include/onnxruntime_c_api.h"
ort_dylib="${ort_dir}/lib/libonnxruntime.${ort_version}.dylib"
if [[ ! -f "$ort_header" || ! -f "$ort_dylib" ]]; then
    printf '%s\n' "==> ONNX Runtime v${ort_version} missing; downloading macOS universal2 release..."
    mkdir -p "$ort_dir"
    ort_tgz="${cache_dir}/onnxruntime-osx-universal2-${ort_version}.tgz"
    curl -L --fail --proto '=https' --tlsv1.2 --progress-bar \
        "https://github.com/microsoft/onnxruntime/releases/download/v${ort_version}/onnxruntime-osx-universal2-${ort_version}.tgz" \
        -o "$ort_tgz"
    actual_sha256="$(shasum -a 256 "$ort_tgz" | awk '{print $1}')"
    if [[ "$actual_sha256" != "$ort_sha256" ]]; then
        rm -f "$ort_tgz"
        printf '%s\n' "Error: ONNX Runtime checksum mismatch (expected ${ort_sha256}, got ${actual_sha256})" >&2
        exit 1
    fi
    ort_tmp="$(mktemp -d "${TMPDIR:-/tmp}/ort-extract.XXXXXX")"
    tar -xzf "$ort_tgz" -C "$ort_tmp"
    rm -rf "${ort_dir}/include" "${ort_dir}/lib"
    cp -R "${ort_tmp}/onnxruntime-osx-universal2-${ort_version}/include" "${ort_dir}/include"
    cp -R "${ort_tmp}/onnxruntime-osx-universal2-${ort_version}/lib" "${ort_dir}/lib"
    rm -rf "$ort_tmp" "$ort_tgz"
fi

# Increment and track build number
build_num_file="${project_dir}/BUILD_NUMBER"
if [[ -f "$build_num_file" ]]; then
    current_build="$(cat "$build_num_file")"
    current_build="${current_build//[[:space:]]/}"
    if [[ "$current_build" =~ ^[0-9]+$ ]]; then
        build_number=$((current_build + 1))
    else
        build_number=1
    fi
else
    build_number=1
fi
printf '%s\n' "$build_number" >"$build_num_file"
export BUILD_NUMBER="$build_number"

build_dir="build"
app_name="${APP_NAME}"
bundle_id="${BUNDLE_ID}"
app_dir="${build_dir}/${app_name}.app"
contents_dir="${app_dir}/Contents"
macos_dir="${contents_dir}/MacOS"
frameworks_dir="${contents_dir}/Frameworks"
resources_dir="${contents_dir}/Resources"

mkdir -p "$macos_dir" "$frameworks_dir" "$resources_dir"

cp -f "${ort_dylib}" "${frameworks_dir}/libonnxruntime.${ort_version}.dylib"
ln -sf "libonnxruntime.${ort_version}.dylib" "${frameworks_dir}/libonnxruntime.dylib"

asr4all_obj="${build_dir}/asr4all_engine.o"
printf '%s\n' "Compiling ASR4ALL C++ ONNX engine..."
arch_flags=()
for arch in $ARCHS; do arch_flags+=(-arch "$arch"); done
clang++ -std=c++17 -O3 -mmacosx-version-min="${MIN_MACOS_VERSION}" "${arch_flags[@]}" \
    -I "${ort_dir}/include" \
    -I Sources/Engine \
    -c Sources/Engine/asr4all_engine.cpp \
    -o "$asr4all_obj"

if [[ -f "VERSION" ]]; then
    cp "VERSION" "${resources_dir}/VERSION"
fi
printf '%s\n' "$build_number" >"${resources_dir}/BUILD_NUMBER"

if [[ -d "Resources" ]]; then
    cp -R Resources/. "${resources_dir}/"
fi

sources=()
while IFS= read -r file; do
    sources+=("$file")
done < <(find Sources/App -type f -name "*.swift" | sort)

printf '%s\n' "Compiling ${app_name} v${VERSION} (Build ${BUILD_NUMBER}) (${#sources[@]} source files) for ${ARCHS}, macOS ${MIN_MACOS_VERSION}+..."
# One compile per architecture with an explicit deployment target (without -target, swiftc targets the
# build machine's macOS version and the app refuses to launch on older systems), then merged with lipo.
slices=()
for arch in $ARCHS; do
    slice="${build_dir}/${app_name}-${arch}"
    swiftc -sdk "$sdk_path" \
        -target "${arch}-apple-macos${MIN_MACOS_VERSION}" \
        -O \
        -whole-module-optimization \
        -Xlinker -dead_strip \
        -import-objc-header Sources/BridgingHeader.h \
        -I Sources/Engine \
        -I "${ort_dir}/include" \
        -I deps/whisper.cpp/include \
        -I deps/whisper.cpp/ggml/include \
        -Xlinker "$asr4all_obj" \
        -Xlinker "$whisper_lib" \
        -L "${ort_dir}/lib" \
        -lonnxruntime \
        -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
        -lc++ \
        -framework Accelerate \
        -framework Metal \
        -framework MetalKit \
        -framework Foundation \
        -framework AVFoundation \
        -framework Cocoa \
        -framework Carbon \
        "${sources[@]}" \
        -o "$slice"
    slices+=("$slice")
done
lipo -create "${slices[@]}" -output "${macos_dir}/${app_name}"
rm -f "${slices[@]}"

# Also symlink CLI binary directly in build/ for easy terminal invocation
ln -sf "${app_name}.app/Contents/MacOS/${app_name}" "${build_dir}/${app_name}"

printf '%s\n' "Generating ${app_name} Info.plist..."
cat <<EOF >"${contents_dir}/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${app_name}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${bundle_id}</string>
    <key>CFBundleName</key>
    <string>${app_name}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS_VERSION}</string>
    <key>LSUIElement</key>
    <${LS_UI_ELEMENT}/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>VoiceBoy needs access to your microphone for real-time live voice transcription.</string>
    <key>NSHumanReadableCopyright</key>
    <string>${COPYRIGHT}</string>
</dict>
</plist>
EOF

printf '%s\n' "Signing ${app_name} bundle..."
# Sign inside-out: nested dylibs keep their own identity/requirement; the custom
# designated requirement applies only to the main bundle (no --deep, which would
# force it onto nested code and break the seal).
for lib in "${frameworks_dir}"/*.dylib; do
    [[ -L "$lib" ]] && continue
    codesign --force --sign - "$lib"
done
codesign --force --sign - --requirements "=designated => identifier \"${bundle_id}\"" "$app_dir"
codesign --verify --deep --strict "$app_dir"

printf '%s\n' "Refreshing macOS LaunchServices cache..."
touch "$app_dir"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R "$app_dir" >/dev/null 2>&1 || true
qlmanage -r cache >/dev/null 2>&1 || true

printf '%s\n' "✅ Build complete:"
printf '%s\n' "   - App Bundle: ${app_dir}"
printf '%s\n' "   - CLI Tool:   ${build_dir}/${app_name}"
