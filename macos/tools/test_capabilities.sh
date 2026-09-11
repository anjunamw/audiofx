#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

developer_frameworks="$(xcode-select -p)/Library/Developer/Frameworks"
developer_libraries="$(xcode-select -p)/Library/Developer/usr/lib"
framework_args=()
if [[ -d "$developer_frameworks/Testing.framework" ]]; then
    # Command Line Tools 28 ships Swift Testing here but does not add its own
    # developer-framework directory to swiftc's default module search path.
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

swift test --package-path "${SCRIPT_DIR}/.." "${framework_args[@]}" --filter DeviceManagerCapabilityTests
