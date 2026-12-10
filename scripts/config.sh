#!/usr/bin/env bash

# VoiceBoy Application Configuration
export APP_NAME="${APP_NAME:-VoiceBoy}"
export BUNDLE_ID="${BUNDLE_ID:-org.futo.voiceboy}"
export MIN_MACOS_VERSION="${MIN_MACOS_VERSION:-12.0}"
# CPU architectures of the app binary. Default: universal (Apple Silicon + Intel, for Macs stuck on macOS 12).
# ARCHS=arm64 make run gives a faster single-architecture build for local development.
export ARCHS="${ARCHS:-arm64 x86_64}"
export COPYRIGHT="${COPYRIGHT:-Copyright © $(date +%Y) FUTO. All rights reserved.}"
export LS_UI_ELEMENT="${LS_UI_ELEMENT:-false}"

# Resolve Version from VERSION file if present
version_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/VERSION"
if [[ -f "$version_file" ]]; then
    file_version="$(cat "$version_file")"
    file_version="${file_version//[[:space:]]/}"
    if [[ -n "$file_version" ]]; then
        export VERSION="${VERSION:-$file_version}"
    fi
fi
export VERSION="${VERSION:-1.0.0}"

# Resolve Build Number from BUILD_NUMBER file if present
build_num_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/BUILD_NUMBER"
if [[ -f "$build_num_file" ]]; then
    file_build="$(cat "$build_num_file")"
    file_build="${file_build//[[:space:]]/}"
    if [[ -n "$file_build" ]]; then
        export BUILD_NUMBER="${BUILD_NUMBER:-$file_build}"
    fi
fi
export BUILD_NUMBER="${BUILD_NUMBER:-1}"
