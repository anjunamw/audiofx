#!/bin/bash
set -euo pipefail

# Command Line Tools installs Swift Testing outside swiftc's default framework
# search path. A full Xcode install does not need these flags, but accepts them.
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

swift test "${framework_args[@]}" --filter 'ConfigurationDocumentTests|EffectCatalogTests|AudioFXEditorModelTests'
