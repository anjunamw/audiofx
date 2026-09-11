#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "${ROOT}/.build_validation"
BUILD_DIR="$(mktemp -d "${ROOT}/.build_validation/audiofx-ring-tests.XXXXXX")"
trap 'rm -rf "${BUILD_DIR}"' EXIT

xcrun swiftc \
    -strict-concurrency=complete \
    -warnings-as-errors \
    "${ROOT}/Sources/audiofx/AudioRuntimeOutputFormat.swift" \
    "${ROOT}/Sources/audiofx/RealtimeAudioRingBuffer.swift" \
    "${ROOT}/tools/ring_buffer_tests/main.swift" \
    -framework AVFAudio \
    -o "${BUILD_DIR}/ring_buffer_tests"

"${BUILD_DIR}/ring_buffer_tests"
