#!/usr/bin/env bash
#
# Audio Effects Distributable Build
# ==============================================================================
# One command, one distributable file. Runs the full test suite, builds the
# release executable, proves the binary embeds no user-specific paths,
# generates the application icon from the repository artwork, assembles the
# "Audio Effects.app" bundle (executable, Info.plist with the microphone usage
# description, SwiftPM resource bundle, bundled default configuration, icon),
# ad-hoc signs and verifies the bundle, proves the staged app's runtime
# dependency doctor passes under a clean configuration home, proves the app
# launches into its waiting state and shuts down cleanly when every configured
# audio device is absent, packages a compressed .dmg with an /Applications
# drag-install link, then mounts the image read-only and proves the packaged
# app's doctor passes from the mounted volume too. Intermediates are removed on
# success and the absolute path of the artifact is printed.
#
# The packaged app is self-sufficient at runtime: it resolves its configuration
# from ~/Library/Application Support/Audio Effects (seeding it from the bundled
# default on first launch), verifies its own resources and AudioUnit
# registrations, and waits — window up, hot-plug aware — instead of failing
# when the configured audio devices are not attached.
#
# USAGE:
#   ./build.sh [OPTIONS]
#
# OPTIONS:
#   -h, --help     Show help
#
# ENVIRONMENT VARIABLES:
#   AUDIOFX_CONFIG_DIR is exported to the app only during validation stages to
#   keep validation state inside .work/ instead of the real Application
#   Support directory.
#
# DEPENDENCIES:
#   Internal: Package.swift, Sources/audiofx/Resources/AppIcon.png,
#             tools/icon_background.swift, config.toml
#   External: swift, sips, iconutil, hdiutil, plutil, codesign, strings, du
#             (swiftly preferred for the test stage; see README.md)
# ==============================================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
REPO_ROOT="$(cd -P -- "${SCRIPT_DIR}/.." && pwd)"
readonly REPO_ROOT
#
# --- Color Definitions -------------------------------------------------------
readonly RST=$'\033[0m'
readonly FG_R=$'\033[31m' FG_G=$'\033[32m' FG_B=$'\033[34m' FG_C=$'\033[36m'
#
# --- Constants ---------------------------------------------------------------
readonly APP_NAME="Audio Effects"
readonly APP_EXECUTABLE="audiofx"
readonly APP_IDENTIFIER="com.anjunamw.audiofx"
readonly APP_VERSION="1.1.4"
readonly APP_MIN_SYSTEM="15.0"
readonly ARTWORK_FILE="${SCRIPT_DIR}/Sources/audiofx/Resources/AppIcon.png"
readonly ICON_TOOL="${SCRIPT_DIR}/tools/icon_background.swift"
readonly DEFAULT_CONFIG="${REPO_ROOT}/config.toml"
readonly RELEASE_BIN="${SCRIPT_DIR}/.build/release/${APP_EXECUTABLE}"
readonly RESOURCE_BUNDLE="${SCRIPT_DIR}/.build/release/audiofx_audiofx.bundle"
readonly WORK_DIR="${SCRIPT_DIR}/.work"
readonly ICON_WORK="${WORK_DIR}/icon"
readonly ICON_FILE="${ICON_WORK}/AppIcon.icns"
readonly STAGE_DIR="${WORK_DIR}/dist"
readonly APP_BUNDLE="${STAGE_DIR}/${APP_NAME}.app"
readonly VALIDATE_CONFIG_HOME="${WORK_DIR}/validate-config"
readonly VALIDATE_GUI_HOME="${WORK_DIR}/gui-config"
readonly VALIDATE_MOUNT="${WORK_DIR}/validate-mnt"
readonly OUTPUT_DIR="${REPO_ROOT}/dist"
readonly ARTIFACT="${OUTPUT_DIR}/Audio-Effects-${APP_VERSION}.dmg"
readonly APP_ARTIFACT="${OUTPUT_DIR}/${APP_NAME}.app"
#
# --- Logging Setup -----------------------------------------------------------
setup_logging() {
    local date_tag
    date_tag="$(date +"%Y%m%d_%H%M%S")"
    LOG_DIR="${SCRIPT_DIR}/logs"
    LOG_FILE="${LOG_DIR}/build-${date_tag}.log"
    mkdir -p "${LOG_DIR}"
    printf '%b\n' "${FG_C}Log file: ${LOG_FILE}${RST}"
    printf '%s build start version=%s\n' "$(date +"%Y-%m-%d %H:%M:%S")" "${APP_VERSION}" >>"${LOG_FILE}"
    return 0
}
#
log() {
    local level="$1" message="$2"
    printf '%s [%s] %s\n' "$(date +"%Y-%m-%d %H:%M:%S")" "${level}" "${message}" >>"${LOG_FILE}"
    return 0
}
#
info() {
    printf '%b\n' "$1"
    log INFO "$1"
    return 0
}
#
fail() {
    printf '%b\n' "${FG_R}ERROR: $1${RST}" >&2
    log ERROR "$1"
    exit "${2:-1}"
}

clear_work_directory() {
    local target="$1"
    case "${target}" in
        "${WORK_DIR}" | "${WORK_DIR}/"*) ;;
        *) fail "Refusing to clear path outside the build workspace: ${target}" 2 ;;
    esac
    if [[ -e "${target}" ]]; then
        rm -rf "${target}"
    fi
    return 0
}

clear_artifact() {
    local target="$1"
    if [[ "${target}" != "${ARTIFACT}" ]]; then
        fail "Refusing to clear unexpected artifact path: ${target}" 2
    fi
    if [[ -e "${target}" ]]; then
        rm -f "${target}"
    fi
    return 0
}
#
# --- Helpers -----------------------------------------------------------------
usage() { printf 'Usage: %s [-h]\n' "${0##*/}"; }
#
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h | --help)
                usage
                exit 0
                ;;
            *)
                printf '%b\n' "${FG_R}ERROR: Unexpected argument: $1${RST}" >&2
                exit 2
                ;;
        esac
    done
    return 0
}
#
preflight() {
    local cmd errors=0
    for cmd in swift strip sips iconutil hdiutil plutil codesign strings du; do
        if ! command -v "${cmd}" >>"${LOG_FILE}" 2>>"${LOG_FILE}"; then
            printf '%b\n' "${FG_R}ERROR: Missing dependency: ${cmd}${RST}" >&2
            errors=$((errors + 1))
        fi
    done
    [[ -f "${SCRIPT_DIR}/Package.swift" ]] || {
        printf '%b\n' "${FG_R}ERROR: Missing Package.swift${RST}" >&2
        errors=$((errors + 1))
    }
    [[ -s "${ARTWORK_FILE}" ]] || {
        printf '%b\n' "${FG_R}ERROR: Missing artwork: ${ARTWORK_FILE}${RST}" >&2
        errors=$((errors + 1))
    }
    [[ -f "${ICON_TOOL}" ]] || {
        printf '%b\n' "${FG_R}ERROR: Missing icon tool: ${ICON_TOOL}${RST}" >&2
        errors=$((errors + 1))
    }
    [[ -f "${DEFAULT_CONFIG}" ]] || {
        printf '%b\n' "${FG_R}ERROR: Missing default configuration: ${DEFAULT_CONFIG}${RST}" >&2
        errors=$((errors + 1))
    }
    ((errors == 0)) || fail "Pre-flight failed with ${errors} problem(s)" 3
    return 0
}
#
run_tests() {
    info "${FG_B}Running the test suite${RST}"
    cd "${SCRIPT_DIR}"
    local test_runner="${SCRIPT_DIR}/tools/test_all.sh"
    [[ -x "${test_runner}" ]] || fail "Missing test runner: ${test_runner}" 4
    "${test_runner}" >>"${LOG_FILE}" 2>>"${LOG_FILE}" ||
        fail "Test suite failed; see the log" 4
    return 0
}
#
generate_icon() {
    info "${FG_B}Generating application icon${RST}"
    clear_work_directory "${ICON_WORK}"
    mkdir -p "${ICON_WORK}/AppIcon.iconset"
    local pad_color
    pad_color="$(swift "${ICON_TOOL}" "${ARTWORK_FILE}" 2>>"${LOG_FILE}")"
    [[ "${pad_color}" =~ ^[0-9A-F]{6}$ ]] || fail "Icon background sampling produced '${pad_color}'" 5
    log INFO "Icon pad color: ${pad_color}"
    local square="${ICON_WORK}/AppIcon-1024.png"
    sips -s format png --resampleHeightWidthMax 1024 --padToHeightWidth 1024 1024 \
        --padColor "${pad_color}" "${ARTWORK_FILE}" --out "${square}" \
        >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    [[ -s "${square}" ]] || fail "Icon padding produced no ${square}" 5
    local size double
    for size in 16 32 128 256 512; do
        double=$((size * 2))
        sips -z "${size}" "${size}" "${square}" \
            --out "${ICON_WORK}/AppIcon.iconset/icon_${size}x${size}.png" \
            >>"${LOG_FILE}" 2>>"${LOG_FILE}"
        sips -z "${double}" "${double}" "${square}" \
            --out "${ICON_WORK}/AppIcon.iconset/icon_${size}x${size}@2x.png" \
            >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    done
    iconutil -c icns -o "${ICON_FILE}" "${ICON_WORK}/AppIcon.iconset" \
        >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    [[ -s "${ICON_FILE}" ]] || fail "iconutil produced no ${ICON_FILE}" 5
    sips -g format "${ICON_FILE}" >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    return 0
}
#
build_release() {
    info "${FG_B}Building release executable${RST}"
    cd "${SCRIPT_DIR}"
    swift build -c release --product "${APP_EXECUTABLE}" \
        -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    [[ -x "${RELEASE_BIN}" ]] || fail "Release binary missing: ${RELEASE_BIN}" 6
    [[ -d "${RESOURCE_BUNDLE}" ]] || fail "SwiftPM resource bundle missing: ${RESOURCE_BUNDLE}" 6
    return 0
}
#
strip_release() {
    info "${FG_B}Stripping build paths from the release executable${RST}"
    strip -S "${RELEASE_BIN}" >>"${LOG_FILE}" 2>>"${LOG_FILE}" ||
        fail "strip failed to remove release debug metadata" 7
    return 0
}
#
verify_portability() {
    info "${FG_B}Verifying the release binary embeds no user-specific paths${RST}"
    local hits
    if LC_ALL=C grep -a -q "/Users/" "${RELEASE_BIN}"; then
        fail "Release binary embeds a home directory path in raw metadata" 7
    fi
    hits="$(strings -a "${RELEASE_BIN}" | awk '/\/Users\// { count++ } END { print count + 0 }')"
    if ((hits > 0)); then
        strings -a "${RELEASE_BIN}" | grep "/Users/" >>"${LOG_FILE}"
        fail "Release binary embeds ${hits} home directory path string(s); see the log" 7
    fi
    hits="$(strings -a "${RELEASE_BIN}" | awk 'tolower($0) ~ /marshall/ && $0 !~ /com\.marshall\.audiofx/ { count++ } END { print count + 0 }')"
    if ((hits > 0)); then
        strings -a "${RELEASE_BIN}" | grep -i "marshall" | grep -v "com\.marshall\.audiofx" >>"${LOG_FILE}"
        fail "Release binary embeds ${hits} user identity string(s); see the log" 7
    fi
    return 0
}
#
write_info_plist() {
    local plist="$1"
    {
        printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>'
        printf '%s\n' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
        printf '%s\n' '<plist version="1.0">'
        printf '%s\n' '<dict>'
        printf '\t<key>CFBundleDevelopmentRegion</key>\n\t<string>en</string>\n'
        printf '\t<key>CFBundleExecutable</key>\n\t<string>%s</string>\n' "${APP_EXECUTABLE}"
        printf '\t<key>CFBundleIconFile</key>\n\t<string>AppIcon</string>\n'
        printf '\t<key>CFBundleIdentifier</key>\n\t<string>%s</string>\n' "${APP_IDENTIFIER}"
        printf '\t<key>CFBundleInfoDictionaryVersion</key>\n\t<string>6.0</string>\n'
        printf '\t<key>CFBundleName</key>\n\t<string>%s</string>\n' "${APP_NAME}"
        printf '\t<key>CFBundleDisplayName</key>\n\t<string>%s</string>\n' "${APP_NAME}"
        printf '\t<key>CFBundlePackageType</key>\n\t<string>APPL</string>\n'
        printf '\t<key>CFBundleShortVersionString</key>\n\t<string>%s</string>\n' "${APP_VERSION}"
        printf '\t<key>CFBundleVersion</key>\n\t<string>%s</string>\n' "${APP_VERSION}"
        printf '\t<key>LSApplicationCategoryType</key>\n\t<string>public.app-category.music</string>\n'
        printf '\t<key>LSMinimumSystemVersion</key>\n\t<string>%s</string>\n' "${APP_MIN_SYSTEM}"
        printf '\t<key>NSHighResolutionCapable</key>\n\t<true/>\n'
        printf '\t<key>NSMicrophoneUsageDescription</key>\n\t<string>Audio Effects processes the system audio stream captured from your selected input device.</string>\n'
        printf '\t<key>NSPrincipalClass</key>\n\t<string>NSApplication</string>\n'
        printf '\t<key>CFBundleDocumentTypes</key>\n\t<array>\n\t\t<dict>\n\t\t\t<key>CFBundleTypeName</key>\n\t\t\t<string>TOML Configuration</string>\n\t\t\t<key>CFBundleTypeRole</key>\n\t\t\t<string>Editor</string>\n\t\t\t<key>LSHandlerRank</key>\n\t\t\t<string>Owner</string>\n\t\t\t<key>LSItemContentTypes</key>\n\t\t\t<array>\n\t\t\t\t<string>com.audiofx.toml</string>\n\t\t\t</array>\n\t\t</dict>\n\t</array>\n'
        printf '\t<key>UTExportedTypeDeclarations</key>\n\t<array>\n\t\t<dict>\n\t\t\t<key>UTTypeIdentifier</key>\n\t\t\t<string>com.audiofx.toml</string>\n\t\t\t<key>UTTypeDescription</key>\n\t\t\t<string>TOML Configuration</string>\n\t\t\t<key>UTTypeConformsTo</key>\n\t\t\t<array>\n\t\t\t\t<string>public.plain-text</string>\n\t\t\t</array>\n\t\t\t<key>UTTypeTagSpecification</key>\n\t\t\t<dict>\n\t\t\t\t<key>public.filename-extension</key>\n\t\t\t\t<array>\n\t\t\t\t\t<string>toml</string>\n\t\t\t\t</array>\n\t\t\t</dict>\n\t\t</dict>\n\t</array>\n'
        printf '%s\n' '</dict>'
        printf '%s\n' '</plist>'
    } >"${plist}"
    return 0
}
#
assemble_bundle() {
    info "${FG_B}Assembling ${APP_NAME}.app${RST}"
    clear_work_directory "${STAGE_DIR}"
    mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
    cp -f "${RELEASE_BIN}" "${APP_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}"
    chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}"
    cp -f "${ICON_FILE}" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
    cp -R "${RESOURCE_BUNDLE}" "${APP_BUNDLE}/Contents/Resources/audiofx_audiofx.bundle"
    cp -f "${DEFAULT_CONFIG}" "${APP_BUNDLE}/Contents/Resources/default-config.toml"
    write_info_plist "${APP_BUNDLE}/Contents/Info.plist"
    printf 'APPL????' >"${APP_BUNDLE}/Contents/PkgInfo"
    ln -sfn /Applications "${STAGE_DIR}/Applications"
    return 0
}
#
verify_bundle() {
    info "${FG_B}Verifying bundle${RST}"
    plutil -lint "${APP_BUNDLE}/Contents/Info.plist" >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    [[ -x "${APP_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}" ]] || fail "Bundle executable missing" 8
    [[ -s "${APP_BUNDLE}/Contents/Resources/AppIcon.icns" ]] || fail "Bundle icon missing" 8
    [[ -d "${APP_BUNDLE}/Contents/Resources/audiofx_audiofx.bundle" ]] || fail "Bundle resource bundle missing" 8
    [[ -s "${APP_BUNDLE}/Contents/Resources/audiofx_audiofx.bundle/Contents/Resources/AppIcon.png" || -s "${APP_BUNDLE}/Contents/Resources/audiofx_audiofx.bundle/AppIcon.png" ]] ||
        fail "Bundle artwork missing inside the resource bundle" 8
    [[ -s "${APP_BUNDLE}/Contents/Resources/default-config.toml" ]] || fail "Bundled default configuration missing" 8
    sips -g format "${APP_BUNDLE}/Contents/Resources/AppIcon.icns" >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    return 0
}
#
sign_bundle() {
    info "${FG_B}Signing the bundle (ad-hoc) and verifying the seal${RST}"
    codesign --force --deep --sign - "${APP_BUNDLE}" >>"${LOG_FILE}" 2>>"${LOG_FILE}" || fail "codesign failed to sign the bundle" 9
    codesign --verify --deep --strict "${APP_BUNDLE}" >>"${LOG_FILE}" 2>>"${LOG_FILE}" || fail "codesign verification failed" 9
    return 0
}
#
validate_staged_doctor() {
    info "${FG_B}Validating the staged app's runtime dependency doctor${RST}"
    clear_work_directory "${VALIDATE_CONFIG_HOME}"
    mkdir -p "${VALIDATE_CONFIG_HOME}"
    local binary="${APP_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}"
    local report="" rc=0
    report="$(AUDIOFX_CONFIG_DIR="${VALIDATE_CONFIG_HOME}" "${binary}" --doctor 2>>"${LOG_FILE}")" || rc=$?
    printf '%s\n' "${report}" >>"${LOG_FILE}"
    ((rc == 0)) || fail "Staged-app doctor exited ${rc}; the report is in the log" 10
    printf '%s' "${report}" | grep -q "resource-bundle: located" || fail "Staged-app doctor cannot locate the resource bundle" 10
    printf '%s' "${report}" | grep -q "config: seeded" || fail "Staged-app doctor did not seed the default configuration" 10
    printf '%s' "${report}" | grep -q "launchable: yes" || fail "Staged-app doctor reports the app as not launchable" 10
    [[ -s "${VALIDATE_CONFIG_HOME}/config.toml" ]] || fail "Doctor reported seeding but ${VALIDATE_CONFIG_HOME}/config.toml is missing" 10
    return 0
}
#
validate_no_device_launch() {
    info "${FG_B}Validating the staged app launches with no configured audio device attached${RST}"
    clear_work_directory "${VALIDATE_GUI_HOME}"
    mkdir -p "${VALIDATE_GUI_HOME}"
    {
        printf '%s\n' '[device]'
        printf '%s\n' 'input = "audiofx Validation Absent Input"'
        printf '%s\n' 'output = "audiofx Validation Absent Output"'
        printf '%s\n' 'sample_rate = 48000'
        printf '%s\n' 'bit_depth = 32'
        printf '%s\n' 'buffer_size = 512'
        printf '%s\n' '[preamp]'
        printf '%s\n' 'gain_db = 0'
    } >"${VALIDATE_GUI_HOME}/config.toml"
    local binary="${APP_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}"
    local gui_log="${VALIDATE_GUI_HOME}/launch.log"
    AUDIOFX_CONFIG_DIR="${VALIDATE_GUI_HOME}" "${binary}" --verbose >>"${gui_log}" 2>>"${gui_log}" &
    local pid=$!
    local attempt=0 waiting_seen=1
    for ((attempt = 0; attempt < 50; attempt++)); do
        kill -0 "${pid}" 2>>"${LOG_FILE}" || break
        if grep -q "Waiting:" "${gui_log}" 2>>"${LOG_FILE}"; then
            waiting_seen=0
            break
        fi
        sleep 0.1
    done
    if ! kill -0 "${pid}" 2>>"${LOG_FILE}"; then
        cat "${gui_log}" >>"${LOG_FILE}"
        fail "Staged app exited instead of entering the waiting state with no devices attached" 11
    fi
    if ((waiting_seen != 0)); then
        if ! kill -TERM "${pid}" 2>>"${LOG_FILE}"; then
            log WARN "failed to terminate staged app process ${pid} after waiting-state timeout"
        fi
        cat "${gui_log}" >>"${LOG_FILE}"
        fail "Staged app never reported the waiting state; see the log" 11
    fi
    sleep 1
    kill -0 "${pid}" 2>>"${LOG_FILE}" || {
        cat "${gui_log}" >>"${LOG_FILE}"
        fail "Staged app died after entering the waiting state" 11
    }
    kill -TERM "${pid}" 2>>"${LOG_FILE}"
    local rc=0
    wait "${pid}" || rc=$?
    cat "${gui_log}" >>"${LOG_FILE}"
    ((rc == 0)) || fail "Staged app exited ${rc} on SIGTERM from the waiting state; a clean shutdown exits 0" 11
    return 0
}
#
package_dmg() {
    info "${FG_B}Packaging disk image${RST}"
    mkdir -p "${OUTPUT_DIR}"
    clear_artifact "${ARTIFACT}"
    hdiutil create -volname "${APP_NAME}" -srcfolder "${STAGE_DIR}" -ov -format UDZO "${ARTIFACT}" >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    [[ -s "${ARTIFACT}" ]] || fail "Disk image was not produced" 12
    hdiutil verify "${ARTIFACT}" >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    return 0
}
#
detach_validate_mount() {
    local attempt
    for attempt in 1 2 3 4 5; do
        if hdiutil detach "${VALIDATE_MOUNT}" >>"${LOG_FILE}" 2>>"${LOG_FILE}"; then
            return 0
        fi
        log WARN "detach attempt ${attempt} reported the mount busy; retrying"
        sleep 1
    done
    hdiutil detach "${VALIDATE_MOUNT}" -force >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    return 0
}
#
validate_dmg() {
    info "${FG_B}Validating the app inside the mounted disk image${RST}"
    clear_work_directory "${VALIDATE_MOUNT}"
    clear_work_directory "${VALIDATE_CONFIG_HOME}"
    mkdir -p "${VALIDATE_MOUNT}" "${VALIDATE_CONFIG_HOME}"
    hdiutil attach "${ARTIFACT}" -readonly -nobrowse -mountpoint "${VALIDATE_MOUNT}" >>"${LOG_FILE}" 2>>"${LOG_FILE}"
    trap detach_validate_mount EXIT
    local binary="${VALIDATE_MOUNT}/${APP_NAME}.app/Contents/MacOS/${APP_EXECUTABLE}"
    local report="" rc=0
    report="$(AUDIOFX_CONFIG_DIR="${VALIDATE_CONFIG_HOME}" "${binary}" --doctor 2>>"${LOG_FILE}")" || rc=$?
    printf '%s\n' "${report}" >>"${LOG_FILE}"
    detach_validate_mount
    trap - EXIT
    ((rc == 0)) || fail "Mounted-image doctor exited ${rc}; the report is in the log" 13
    printf '%s' "${report}" | grep -q "config: seeded" || fail "Mounted-image doctor did not seed the default configuration from the read-only volume" 13
    printf '%s' "${report}" | grep -q "launchable: yes" || fail "Mounted-image doctor reports the app as not launchable" 13
    return 0
}
#
publish_app_bundle() {
    info "${FG_B}Publishing signed app bundle${RST}"
    if [[ -e "${APP_ARTIFACT}" ]]; then
        rm -rf "${APP_ARTIFACT}"
    fi
    cp -R "${APP_BUNDLE}" "${APP_ARTIFACT}"
    codesign --verify --deep --strict "${APP_ARTIFACT}" >>"${LOG_FILE}" 2>>"${LOG_FILE}" ||
        fail "Published app bundle failed codesign verification" 14
    return 0
}
#
cleanup_intermediates() {
    clear_work_directory "${WORK_DIR}"
    return 0
}
#
report() {
    local size
    size="$(du -h "${ARTIFACT}" | awk '{ print $1 }')"
    info "${FG_G}Artifact: ${ARTIFACT} (${size})${RST}"
    printf '%s\n' "${ARTIFACT}"
    return 0
}
#
# --- Main --------------------------------------------------------------------
main() {
    setup_logging
    parse_args "$@"
    preflight
    run_tests
    generate_icon
    build_release
    strip_release
    verify_portability
    assemble_bundle
    verify_bundle
    sign_bundle
    validate_staged_doctor
    validate_no_device_launch
    package_dmg
    validate_dmg
    publish_app_bundle
    cleanup_intermediates
    report
    return 0
}
main "$@"
