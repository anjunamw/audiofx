#!/usr/bin/env bash
set -euo pipefail

MACOS_PACKAGE_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "${MACOS_PACKAGE_DIR}/.build_validation"
BUILD_DIR="$(mktemp -d "${MACOS_PACKAGE_DIR}/.build_validation/audiofx-ring-tests.XXXXXX")"
trap 'rm -rf "${BUILD_DIR}"' EXIT

xcrun swiftc \
    -strict-concurrency=complete \
    -warnings-as-errors \
    "${MACOS_PACKAGE_DIR}/Sources/audiofx/AudioRuntimeOutputFormat.swift" \
    "${MACOS_PACKAGE_DIR}/Sources/audiofx/RealtimeAudioRingBuffer.swift" \
    "${MACOS_PACKAGE_DIR}/tools/ring_buffer_tests/main.swift" \
    -framework AVFAudio \
    -o "${BUILD_DIR}/ring_buffer_tests"

"${BUILD_DIR}/ring_buffer_tests"
