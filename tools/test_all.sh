#!/bin/bash
set -euo pipefail

# Command Line Tools ships Swift Testing outside swiftc's default framework
# search path. Supplying the flags at the command level is important: unlike
# target-local Package.swift settings, these also reach SwiftPM's generated
# package-test runner, so the tests are executed rather than merely compiled.
developer_frameworks="$(xcode-select -p)/Library/Developer/Frameworks"
developer_libraries="$(xcode-select -p)/Library/Developer/usr/lib"
framework_args=()
if [[ -d "$developer_frameworks/Testing.framework" ]]; then
    framework_args=(
        -Xswiftc -F
        -Xswiftc "$developer_frameworks"
        -Xlinker -F
        -Xlinker "$developer_frameworks"
        -Xlinker -rpath
        -Xlinker "$developer_frameworks"
        -Xlinker -rpath
        -Xlinker "$developer_libraries"
    )
fi

swift test \
    "${framework_args[@]}" \
    --enable-swift-testing \
    --disable-xctest \
    -Xswiftc -strict-concurrency=complete \
    -Xswiftc -warnings-as-errors
