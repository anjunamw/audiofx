#!/usr/bin/env bash
#
# ffx — audiofx DSP Controller
# ==============================================================================
# Self-installing controller for the audiofx system-wide audio DSP pipeline.
# Routes system audio through a virtual capture device into the audiofx engine
# and out to a physical output device:  bridge -> audiofx -> output.
#
# On every run it self-heals its environment: installs Homebrew if absent,
# installs the Xcode Command Line Tools if the Swift toolchain is missing,
# installs the SwitchAudioSource and jq CLIs, installs the BlackHole virtual
# audio driver, and (re)builds the audiofx release binary whenever sources or
# the package manifest are newer than the existing build.
#
# Side effects: switches the active macOS input/output audio devices, installs
# Homebrew packages and a cask, may trigger a Command Line Tools install, spawns
# and kills a background audiofx daemon, writes a PID/log file beside the script,
# An optional `eq-svg` command renders a static EQ response into EQs/; the
# persistent app's interactive EQ view replaces the old per-invocation render.
#
# USAGE:
#   ./ffx.sh start      Start DSP pipeline and persistent native control window
#   ./ffx.sh stop       Stop DSP pipeline (restore direct output)
#   ./ffx.sh restart    Restart DSP pipeline
#   ./ffx.sh levels     Compatibility alias for start
#   ./ffx.sh reload     Reload config.toml without restarting (sends SIGHUP)
#   ./ffx.sh eq-svg     Render a static SVG of the configured EQ response
#   ./ffx.sh debug      Show current devices and audiofx status
#   ./ffx.sh            Show current status
#   ./ffx.sh help       Show usage
#
# ENVIRONMENT VARIABLES:
#   FFX_MIC_DEVICE      System input device to select on start (optional;
#                       prefix-matched). Empty disables input switching.
#   FFX_REPAIR_CLT      When set to 1, permits the destructive Command Line
#                       Tools reinstall recovery path (off by default).
#
# DEPENDENCIES:
#   External: bash 4+, swift (Xcode CLT), SwitchAudioSource, jq, brew, awk,
#             curl, date, find. Missing dependencies are installed automatically.
# ==============================================================================
set -Eeuo pipefail
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:${PATH}"
SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
OS="$(uname -s)"
readonly OS

readonly AUDIOFX_BIN="${SCRIPT_DIR}/.build/release/audiofx"
REPO_ROOT="$(cd -P -- "${SCRIPT_DIR}/.." && pwd)"
readonly REPO_ROOT
readonly AUDIOFX_CONFIG="${REPO_ROOT}/config.toml"
readonly CONTROLLER_LOG="${SCRIPT_DIR}/.ffx-controller.log"
readonly AUDIOFX_SOURCES="${SCRIPT_DIR}/Sources"
readonly AUDIOFX_PACKAGE="${SCRIPT_DIR}/Package.swift"
readonly AUDIOFX_PID_FILE="${SCRIPT_DIR}/.audiofx.pid"
readonly AUDIOFX_READY_FILE="${SCRIPT_DIR}/.audiofx.ready"
readonly AUDIOFX_LOG="${SCRIPT_DIR}/.audiofx.log"
readonly MIC_DEVICE="${FFX_MIC_DEVICE-}"

readonly FG_R=$'\033[0;31m'
readonly FG_G=$'\033[0;32m'
readonly FG_Y=$'\033[1;33m'
readonly FG_C=$'\033[0;36m'
readonly FG_P=$'\033[0;35m'
readonly RST=$'\033[0m'

# ---------- Diagnostics ----------

on_error() {
    local rc=$? line="${BASH_LINENO[0]}" cmd="${BASH_COMMAND}"
    printf '%sERROR: Command failed (rc=%d) at line %d: %s%s\n' "${FG_R}" "${rc}" "${line}" "${cmd}" "${RST}" >&2
}
trap on_error ERR

die() {
    local msg="$1" rc="${2:-1}"
    printf '%sERROR: %s%s\n' "${FG_R}" "${msg}" "${RST}" >&2
    printf '  Function: %s\n' "${FUNCNAME[1]:-main}" >&2
    exit "${rc}"
}

# ---------- Privileged execution ----------

can_run_privileged() { [[ "${EUID}" -eq 0 ]] || command -v sudo >>"${CONTROLLER_LOG}" 2>&1; }

require_sudo() {
    can_run_privileged || die "Requires root or sudo, neither available" 3
    if [[ "${EUID}" -ne 0 ]]; then
        printf '  %s[setup]%s Authenticating sudo (required for system changes)...\n' "${FG_C}" "${RST}"
        sudo -v || die "sudo authentication failed" 3
    fi
    return 0
}

run_privileged() {
    if [[ "${EUID}" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

# ---------- Config access ----------

config_value() {
    local section="$1" key="$2"
    [[ -f "${AUDIOFX_CONFIG}" ]] || return 0
    awk -v want_section="${section}" -v want_key="${key}" '
        /^[ \t]*#/ { next }
        /^[ \t]*\[/ {
            cur = $0
            sub(/^[ \t]*\[+/, "", cur)
            sub(/\]+.*$/, "", cur)
            gsub(/[ \t]/, "", cur)
            next
        }
        {
            line = $0
            sub(/#.*$/, "", line)
            eq = index(line, "=")
            if (eq == 0) next
            k = substr(line, 1, eq - 1)
            gsub(/[ \t]/, "", k)
            v = substr(line, eq + 1)
            sub(/^[ \t]+/, "", v)
            sub(/[ \t\r]+$/, "", v)
            sub(/^"/, "", v)
            sub(/"$/, "", v)
            if (cur == want_section && k == want_key) { print v; exit }
        }
    ' "${AUDIOFX_CONFIG}"
    return 0
}

# ---------- Dependency self-install ----------

ensure_homebrew() {
    command -v brew >>"${CONTROLLER_LOG}" 2>&1 && return 0
    printf '  %s[setup]%s Homebrew not found — installing...\n' "${FG_C}" "${RST}"
    local installer="${SCRIPT_DIR}/.work/homebrew-install.sh"
    mkdir -p "${SCRIPT_DIR}/.work"
    curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh -o "${installer}" ||
        die "Homebrew installer download failed" 3
    NONINTERACTIVE=1 bash "${installer}" || die "Homebrew installation failed — see https://brew.sh" 3
    rm -f "${installer}"
    hash -r
    command -v brew >>"${CONTROLLER_LOG}" 2>&1 ||
        die "Homebrew installed but 'brew' not on PATH (expected /opt/homebrew/bin or /usr/local/bin) — open a new shell and re-run ffx" 3
    return 0
}

ensure_tools() {
    ensure_homebrew
    command -v SwitchAudioSource >>"${CONTROLLER_LOG}" 2>&1 || {
        printf '  %s[setup]%s Installing switchaudio-osx...\n' "${FG_C}" "${RST}"
        brew install switchaudio-osx || die "failed to install switchaudio-osx" 3
    }
    command -v jq >>"${CONTROLLER_LOG}" 2>&1 || {
        printf '  %s[setup]%s Installing jq...\n' "${FG_C}" "${RST}"
        brew install jq || die "failed to install jq" 3
    }
    return 0
}

ensure_xcode_clt() {
    if xcode-select -p >>"${CONTROLLER_LOG}" 2>&1 && command -v swift >>"${CONTROLLER_LOG}" 2>&1; then
        return 0
    fi
    printf '  %s[setup]%s Swift toolchain not found — installing Command Line Tools...\n' "${FG_C}" "${RST}"
    xcode-select --install >>"${CONTROLLER_LOG}" 2>&1 || die "Command Line Tools installer failed; see ${CONTROLLER_LOG}" 3
    local retries=0
    while [[ "${retries}" -lt 120 ]]; do
        if xcode-select -p >>"${CONTROLLER_LOG}" 2>&1 && command -v swift >>"${CONTROLLER_LOG}" 2>&1; then
            printf '  %s[setup]%s Command Line Tools ready\n' "${FG_G}" "${RST}"
            return 0
        fi
        sleep 5
        retries=$((retries + 1))
    done
    die "Command Line Tools install did not complete. Finish the installer dialog (or run: xcode-select --install) then re-run ffx." 3
}

ensure_blackhole() {
    ensure_tools
    local bridge
    bridge="$(config_value device input)"
    [[ -n "${bridge}" ]] || bridge="BlackHole 2ch"
    local present
    present="$(SwitchAudioSource -a -t output -f json 2>&1 |
        jq -sr --arg n "${bridge}" 'map(select(.name == $n)) | first | .name // empty')" || present=""
    [[ -n "${present}" ]] && return 0
    printf '  %s[setup]%s %s not found — installing BlackHole virtual audio driver...\n' "${FG_C}" "${RST}" "${bridge}"
    brew install --cask blackhole-2ch || die "BlackHole installation failed (brew install --cask blackhole-2ch)" 3
    printf '  %s[setup]%s BlackHole installed — waiting for the audio driver to register...\n' "${FG_G}" "${RST}"
    local retries=0
    while [[ "${retries}" -lt 10 ]]; do
        present="$(SwitchAudioSource -a -t output -f json 2>&1 |
            jq -sr --arg n "${bridge}" 'map(select(.name == $n)) | first | .name // empty')" || present=""
        [[ -n "${present}" ]] && break
        sleep 1
        retries=$((retries + 1))
    done
    [[ -n "${present}" ]] || die "${bridge} installed but not visible — a reboot is required, then re-run ffx" 3
    printf '  %s[setup]%s %s ready\n' "${FG_G}" "${RST}" "${bridge}"
    return 0
}

ensure_built() {
    ensure_xcode_clt
    local needs_rebuild="false"
    if [[ ! -f "${AUDIOFX_BIN}" ]]; then
        needs_rebuild="true"
    elif [[ "${AUDIOFX_PACKAGE}" -nt "${AUDIOFX_BIN}" ]]; then
        needs_rebuild="true"
    fi
    if [[ "${needs_rebuild}" == "false" ]]; then
        local src
        while IFS= read -r -d '' src || [[ -n "${src:-}" ]]; do
            if [[ "${src}" -nt "${AUDIOFX_BIN}" ]]; then
                needs_rebuild="true"
                break
            fi
        done < <(find "${AUDIOFX_SOURCES}" -type f -print0 2>>"${CONTROLLER_LOG}")
    fi
    [[ "${needs_rebuild}" == "true" ]] || return 0
    printf '  %s[audiofx]%s Building...\n' "${FG_C}" "${RST}"
    local build_output
    if build_output="$(swift build -c release --package-path "${SCRIPT_DIR}" 2>&1)"; then
        printf '  %s[audiofx]%s Build complete\n' "${FG_G}" "${RST}"
        return 0
    fi
    repair_clt_if_corrupt "${build_output}" || return 1
    if swift build -c release --package-path "${SCRIPT_DIR}"; then
        printf '  %s[audiofx]%s Build complete\n' "${FG_G}" "${RST}"
        return 0
    fi
    die "Build failed — see the swift build output above" 1
}

repair_clt_if_corrupt() {
    local build_output="$1"
    if ! printf '%s' "${build_output}" |
        grep -q "cannot be resolved without a contextual type\|has no member\|Invalid manifest\|Undefined symbols.*PackageDescription\|No developer tools were found"; then
        printf '%s\n' "${build_output}" >&2
        return 1
    fi
    if [[ "${FFX_REPAIR_CLT:-0}" != "1" ]]; then
        printf '%s\n' "${build_output}" >&2
        printf '%s[audiofx]%s Toolchain appears corrupt. Re-run with FFX_REPAIR_CLT=1 to reinstall the Command Line Tools, or repair manually:\n' "${FG_Y}" "${RST}" >&2
        printf '    sudo rm -rf /Library/Developer/CommandLineTools && xcode-select --install\n' >&2
        return 1
    fi
    printf '  %s[setup]%s FFX_REPAIR_CLT=1 — reinstalling Command Line Tools (this takes several minutes)...\n' "${FG_C}" "${RST}"
    require_sudo
    run_privileged rm -rf /Library/Developer/CommandLineTools
    rm -rf "${SCRIPT_DIR}/.build" 2>>"${CONTROLLER_LOG}" || die "Cannot clear the local build cache" 3
    rm -rf "${HOME}/Library/Caches/org.swift.swiftpm" 2>>"${CONTROLLER_LOG}" || die "Cannot clear the Swift package cache" 3
    ensure_xcode_clt
    printf '  %s[setup]%s Command Line Tools reinstalled — retrying build...\n' "${FG_G}" "${RST}"
    return 0
}

# ---------- Device helpers ----------

get_device_id() {
    local name="$1" type="$2" result
    result="$(SwitchAudioSource -a -t "${type}" -f json |
        jq -sr --arg name "${name}" --arg type "${type}" 'map(select(.type==$type and (.name | startswith($name)))) | first | .id // empty')" || result=""
    printf '%s' "${result}"
    return 0
}

get_current() {
    local type="$1" result
    result="$(SwitchAudioSource -c -t "${type}" -f json | jq -r .name)" || result="unknown"
    printf '%s' "${result}"
    return 0
}

switch_device() {
    local id="$1" type="$2"
    [[ -z "${id}" ]] && return 0
    if [[ "${type}" == "output" ]]; then
        SwitchAudioSource -i "${id}" >>"${CONTROLLER_LOG}" 2>&1
    else
        SwitchAudioSource -i "${id}" -t input >>"${CONTROLLER_LOG}" 2>&1
    fi
    return 0
}

restore_output() {
    local output
    output="$(config_value device output)"
    local out_id
    out_id=""
    if [[ -n "${output}" ]]; then
        out_id="$(get_device_id "${output}" output)"
    fi
    if [[ -n "${out_id}" ]]; then
        switch_device "${out_id}" output
        printf '  %s[output]%s Restored to %s\n' "${FG_G}" "${RST}" "${output}"
        return 0
    fi
    local builtin_id
    builtin_id="$(SwitchAudioSource -a -t output -f json |
        jq -sr 'map(select(.type=="output" and (.name | test("Speakers$")))) | first | .id // empty')" || builtin_id=""
    if [[ -n "${builtin_id}" ]]; then
        switch_device "${builtin_id}" output
        printf '  %s[output]%s %s not found — restored to built-in speakers\n' "${FG_Y}" "${RST}" "${output}"
    fi
    return 0
}

# ---------- Process management ----------

audiofx_running() {
    [[ -f "${AUDIOFX_PID_FILE}" ]] || return 1
    local pid
    pid="$(<"${AUDIOFX_PID_FILE}")"
    [[ -n "${pid}" ]] || return 1
    if ! kill -0 "${pid}" 2>>"${CONTROLLER_LOG}"; then
        rm -f "${AUDIOFX_PID_FILE}" "${AUDIOFX_READY_FILE}"
        return 1
    fi
    local command_line
    if ! command_line="$(ps -p "${pid}" -o command= 2>>"${CONTROLLER_LOG}")"; then
        rm -f "${AUDIOFX_PID_FILE}" "${AUDIOFX_READY_FILE}"
        return 1
    fi
    if [[ "${command_line}" != *"${AUDIOFX_BIN}"* ]]; then
        rm -f "${AUDIOFX_PID_FILE}" "${AUDIOFX_READY_FILE}"
        return 1
    fi
    return 0
}

audiofx_start() {
    if audiofx_running; then
        local running_pid
        running_pid="$(<"${AUDIOFX_PID_FILE}")"
        kill -USR1 "${running_pid}" 2>>"${CONTROLLER_LOG}" || die "Cannot reveal the running audiofx window" 1
        printf '  %s[audiofx]%s Already running — opened control window\n' "${FG_Y}" "${RST}"
        return 0
    fi
    ensure_built || return 1
    [[ -f "${AUDIOFX_CONFIG}" ]] || die "config not found at ${AUDIOFX_CONFIG}" 3
    # The AppKit control window and DSP engine deliberately live in the same
    # process.  nohup keeps both alive after this controller command returns.
    rm -f "${AUDIOFX_READY_FILE}"
    # Use env arguments instead of shell prefix assignments because these path
    # constants are intentionally readonly in the controller shell.
    env AUDIOFX_PID_FILE="${AUDIOFX_PID_FILE}" \
        AUDIOFX_READY_FILE="${AUDIOFX_READY_FILE}" \
        nohup "${AUDIOFX_BIN}" --config "${AUDIOFX_CONFIG}" --verbose --monitor >"${AUDIOFX_LOG}" 2>&1 &
    local pid=$!
    printf '%d' "${pid}" >"${AUDIOFX_PID_FILE}"
    local attempt
    for ((attempt = 0; attempt < 150; attempt++)); do
        if [[ -f "${AUDIOFX_READY_FILE}" ]] && kill -0 "${pid}" 2>>"${CONTROLLER_LOG}"; then
            printf '  %s[audiofx]%s Started (PID %d)\n' "${FG_G}" "${RST}" "${pid}"
            return 0
        fi
        kill -0 "${pid}" 2>>"${CONTROLLER_LOG}" || break
        sleep 0.1
    done

    printf '  %s[audiofx]%s Startup did not reach ready state — check %s%s\n' \
        "${FG_R}" "${RST}" "${AUDIOFX_LOG}" "${RST}" >&2
    if kill -0 "${pid}" 2>>"${CONTROLLER_LOG}"; then
        kill "${pid}" 2>>"${CONTROLLER_LOG}" || die "Cannot stop audiofx process ${pid}" 1
        for ((attempt = 0; attempt < 30; attempt++)); do
            kill -0 "${pid}" 2>>"${CONTROLLER_LOG}" || break
            sleep 0.1
        done
        if kill -0 "${pid}" 2>>"${CONTROLLER_LOG}"; then
            kill -9 "${pid}" 2>>"${CONTROLLER_LOG}" || die "Cannot terminate audiofx process ${pid}" 1
        fi
    fi
    rm -f "${AUDIOFX_PID_FILE}" "${AUDIOFX_READY_FILE}"
    return 1
}

audiofx_stop() {
    [[ -f "${AUDIOFX_PID_FILE}" ]] || return 0
    local pid
    pid="$(<"${AUDIOFX_PID_FILE}")"
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>>"${CONTROLLER_LOG}"; then
        kill "${pid}" 2>>"${CONTROLLER_LOG}" || die "Cannot stop audiofx process ${pid}" 1
        local attempt
        for ((attempt = 0; attempt < 30; attempt++)); do
            kill -0 "${pid}" 2>>"${CONTROLLER_LOG}" || break
            sleep 0.1
        done
        if kill -0 "${pid}" 2>>"${CONTROLLER_LOG}"; then
            printf '  %s[audiofx]%s Graceful shutdown timed out — forcing exit\n' "${FG_Y}" "${RST}" >&2
            kill -9 "${pid}" 2>>"${CONTROLLER_LOG}" || die "Cannot terminate audiofx process ${pid}" 1
        fi
        printf '  %s[audiofx]%s Stopped (PID %d)\n' "${FG_G}" "${RST}" "${pid}"
    fi
    rm -f "${AUDIOFX_PID_FILE}" "${AUDIOFX_READY_FILE}"
    return 0
}

# ---------- Commands ----------

cmd_start() {
    ensure_blackhole
    local bridge bridge_id mic_id
    bridge="$(config_value device input)"
    [[ -n "${bridge}" ]] || bridge="BlackHole 2ch"
    bridge_id="$(get_device_id "${bridge}" output)"
    [[ -n "${bridge_id}" ]] || die "${bridge} not found among output devices" 3
    switch_device "${bridge_id}" output
    if [[ -n "${MIC_DEVICE}" ]]; then
        mic_id="$(get_device_id "${MIC_DEVICE}" input)"
        [[ -n "${mic_id}" ]] && switch_device "${mic_id}" input
    fi
    audiofx_start || {
        restore_output
        return 1
    }
    print_status
    return 0
}

cmd_stop() {
    audiofx_stop
    ensure_tools
    restore_output
    print_status
    return 0
}

cmd_levels() {
    printf '  %s[audiofx]%s "levels" is now built into the persistent control app\n' "${FG_C}" "${RST}"
    cmd_start
}

cmd_reload() {
    if ! audiofx_running; then
        printf '  %s[audiofx]%s Not running — nothing to reload\n' "${FG_R}" "${RST}" >&2
        return 1
    fi
    local pid
    pid="$(<"${AUDIOFX_PID_FILE}")"
    kill -HUP "${pid}" 2>>"${CONTROLLER_LOG}"
    printf '  %s[audiofx]%s Sent SIGHUP to PID %d — config reloading\n' "${FG_G}" "${RST}" "${pid}"
    return 0
}

cmd_debug() {
    ensure_tools
    print_status
    printf '\n%s=== Available Devices ===%s\n' "${FG_C}" "${RST}"
    SwitchAudioSource -a -f json | jq -r '"\(.type): \(.name) (ID: \(.id))"' || die "Cannot enumerate audio devices" 1
    printf '\n%s=== audiofx ===%s\n' "${FG_C}" "${RST}"
    if audiofx_running; then
        local pid
        pid="$(<"${AUDIOFX_PID_FILE}")"
        printf '  PID: %s\n' "${pid}"
        ps -p "${pid}" -o pid=,pcpu=,rss=,etime=,command= 2>>"${CONTROLLER_LOG}"
    else
        printf '  Not running\n'
    fi
    if [[ -f "${AUDIOFX_LOG}" ]]; then
        printf '\n%s=== Last 10 lines of audiofx log ===%s\n' "${FG_C}" "${RST}"
        awk '{ lines[NR % 10] = $0 } END { first = NR > 10 ? NR - 9 : 1; for (i = first; i <= NR; i++) print lines[i % 10] }' "${AUDIOFX_LOG}"
    fi
    return 0
}

print_status() {
    ensure_tools
    local in_name out_name
    in_name="$(get_current input)"
    out_name="$(get_current output)"
    printf '%sCurrent:%s\n' "${FG_C}" "${RST}"
    printf '  Input:  %s%s%s\n' "${FG_R}" "${in_name}" "${RST}"
    printf '  Output: %s%s%s\n' "${FG_Y}" "${out_name}" "${RST}"
    if audiofx_running; then
        local pid
        pid="$(<"${AUDIOFX_PID_FILE}")"
        printf '  DSP:    %sRunning%s (PID %s)\n' "${FG_G}" "${RST}" "${pid}"
    else
        printf '  DSP:    %sOff%s\n' "${FG_P}" "${RST}"
    fi
    return 0
}

# ---------- EQ curve renderer ----------
# Parses config.toml, computes the composite magnitude response of the EQ
# chain (preamp + bands + high_pass + low_pass) using RBJ biquad cookbook
# formulas evaluated at the configured sample rate, and emits an SVG plot
# to EQs/YYMMDD_hhmm-eq.svg with a parameter block summarizing the config.

render_eq_svg() {
    local config="${AUDIOFX_CONFIG}"
    [[ -f "${config}" ]] || return 0
    local out_dir="${REPO_ROOT}/EQs"
    [[ -d "${out_dir}" ]] || mkdir -p "${out_dir}"
    local ts render_ts out
    ts="$(date +%y%m%d_%H%M)"
    render_ts="$(date +'%Y-%m-%d %H:%M:%S %Z')"
    out="${out_dir}/${ts}-eq.svg"
    awk -v RENDERED="${render_ts}" -v CONFIG_PATH="${config##*/}" \
        -f "${SCRIPT_DIR}/tools/eq_response.awk" "${config}" >"${out}.tmp" 2>"${out_dir}/.render.err" || {
        rm -f "${out}.tmp"
        printf '  %s[eq-svg]%s Render failed (see %s/.render.err)\n' "${FG_Y}" "${RST}" "${out_dir}" >&2
        return 1
    }
    mv -f "${out}.tmp" "${out}"
    rm -f "${out_dir}/.render.err"
    printf '  %s[eq-svg]%s %s\n' "${FG_C}" "${RST}" "${out}"
    return 0
}

usage() {
    printf '%sffx — audiofx DSP Controller%s\n\n' "${FG_C}" "${RST}"
    printf '  start      Start DSP pipeline and persistent native control window\n'
    printf '  stop       Stop DSP pipeline (restore direct output)\n'
    printf '  restart    Restart DSP pipeline\n'
    printf '  levels     Compatibility alias for start\n'
    printf '  reload     Reload config.toml without restarting\n'
    printf '  eq-svg     Render a static SVG of the configured EQ response\n'
    printf '  debug      Show current devices and audiofx status\n'
    printf '  (no args)  Show current status\n'
    return 0
}

main() {
    [[ "${OS}" == "Darwin" ]] || die "macOS only (detected ${OS})" 3
    local rc=0
    case "${1:-}" in
        start) cmd_start || rc=$? ;;
        stop) cmd_stop || rc=$? ;;
        restart)
            cmd_stop || rc=$?
            cmd_start || rc=$?
            ;;
        levels) cmd_levels || rc=$? ;;
        reload) cmd_reload || rc=$? ;;
        eq-svg) render_eq_svg || rc=$? ;;
        debug) cmd_debug || rc=$? ;;
        help | -h | --help) usage ;;
        *) print_status || rc=$? ;;
    esac
    return "${rc}"
}
main "$@"
