#!/usr/bin/env bash
#
# ffx — audiofx DSP Controller
# ==============================================================================
# Self-installing controller for the audiofx system-wide audio DSP pipeline.
# Captures system audio through the native Core Audio process-tap API, sends it
# through the audiofx engine, and plays the result on a physical output device.
#
# The source controller repairs the Swift build toolchain when necessary and
# rebuilds the release binary whenever sources or the package manifest change.
# Homebrew audio-routing tools are needed only for debug commands, an optional
# microphone override, or an explicitly configured legacy loopback device.
#
# Side effects: may trigger a Command Line Tools install for source builds,
# spawns and kills a background audiofx daemon, writes a PID/log file beside the
# script, and changes the default input only when FFX_MIC_DEVICE is configured.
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
#   Source workflow: bash, swift (Xcode CLT), awk, date, find.
#   The distributed Audio Effects.app carries its compiled runtime and needs
#   none of these developer tools.
# ==============================================================================
set -Eeuo pipefail
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:${PATH}"
SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
OS="$(uname -s)"
readonly OS

readonly AUDIOFX_BIN="${SCRIPT_DIR}/.build/release/audiofx"
readonly AUDIOFX_CONFIG="${SCRIPT_DIR}/config.toml"
readonly AUDIOFX_SOURCES="${SCRIPT_DIR}/Sources/audiofx"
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

can_run_privileged() { [[ ${EUID} -eq 0 ]] || command -v sudo >/dev/null 2>&1; }

require_sudo() {
    can_run_privileged || die "Requires root or sudo, neither available" 3
    if [[ ${EUID} -ne 0 ]]; then
        printf '  %s[setup]%s Authenticating sudo (required for system changes)...\n' "${FG_C}" "${RST}"
        sudo -v || die "sudo authentication failed" 3
    fi
    return 0
}

run_privileged() {
    if [[ ${EUID} -eq 0 ]]; then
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

uses_native_capture() {
    local capture
    capture="$(config_value device input)"
    capture="$(printf '%s' "${capture}" | tr '[:upper:]' '[:lower:]')"
    [[ "${capture}" == "system audio" ]]
}

# ---------- Dependency self-install ----------

ensure_homebrew() {
    command -v brew >/dev/null 2>&1 && return 0
    printf '  %s[setup]%s Homebrew not found — installing...\n' "${FG_C}" "${RST}"
    NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" \
        || die "Homebrew installation failed — see https://brew.sh" 3
    hash -r
    command -v brew >/dev/null 2>&1 \
        || die "Homebrew installed but 'brew' not on PATH (expected /opt/homebrew/bin or /usr/local/bin) — open a new shell and re-run ffx" 3
    return 0
}

ensure_tools() {
    ensure_homebrew
    command -v SwitchAudioSource >/dev/null 2>&1 || {
        printf '  %s[setup]%s Installing switchaudio-osx...\n' "${FG_C}" "${RST}"
        brew install switchaudio-osx || die "failed to install switchaudio-osx" 3
    }
    command -v jq >/dev/null 2>&1 || {
        printf '  %s[setup]%s Installing jq...\n' "${FG_C}" "${RST}"
        brew install jq || die "failed to install jq" 3
    }
    return 0
}

ensure_xcode_clt() {
    if xcode-select -p >/dev/null 2>&1 && command -v swift >/dev/null 2>&1; then
        return 0
    fi
    printf '  %s[setup]%s Swift toolchain not found — installing Command Line Tools...\n' "${FG_C}" "${RST}"
    xcode-select --install >/dev/null 2>&1 || true
    local retries=0
    while [[ ${retries} -lt 120 ]]; do
        if xcode-select -p >/dev/null 2>&1 && command -v swift >/dev/null 2>&1; then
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
    present="$(SwitchAudioSource -a -t output -f json 2>&1 \
        | jq -r --arg n "${bridge}" 'select(.name == $n) | .name' | head -n1)" || present=""
    [[ -n "${present}" ]] && return 0
    printf '  %s[setup]%s %s not found — installing BlackHole virtual audio driver...\n' "${FG_C}" "${RST}" "${bridge}"
    brew install --cask blackhole-2ch || die "BlackHole installation failed (brew install --cask blackhole-2ch)" 3
    printf '  %s[setup]%s BlackHole installed — waiting for the audio driver to register...\n' "${FG_G}" "${RST}"
    local retries=0
    while [[ ${retries} -lt 10 ]]; do
        present="$(SwitchAudioSource -a -t output -f json 2>&1 \
            | jq -r --arg n "${bridge}" 'select(.name == $n) | .name' | head -n1)" || present=""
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
        done < <(find "${AUDIOFX_SOURCES}" -name '*.swift' -print0 2>/dev/null)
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
    if ! printf '%s' "${build_output}" \
        | grep -q "cannot be resolved without a contextual type\|has no member\|Invalid manifest\|Undefined symbols.*PackageDescription\|No developer tools were found"; then
        printf '%s\n' "${build_output}" | tail -20 >&2
        return 1
    fi
    if [[ "${FFX_REPAIR_CLT:-0}" != "1" ]]; then
        printf '%s\n' "${build_output}" | tail -20 >&2
        printf '%s[audiofx]%s Toolchain appears corrupt. Re-run with FFX_REPAIR_CLT=1 to reinstall the Command Line Tools, or repair manually:\n' "${FG_Y}" "${RST}" >&2
        printf '    sudo rm -rf /Library/Developer/CommandLineTools && xcode-select --install\n' >&2
        return 1
    fi
    printf '  %s[setup]%s FFX_REPAIR_CLT=1 — reinstalling Command Line Tools (this takes several minutes)...\n' "${FG_C}" "${RST}"
    require_sudo
    run_privileged rm -rf /Library/Developer/CommandLineTools
    rm -rf "${SCRIPT_DIR}/.build" 2>/dev/null || true
    rm -rf "${HOME}/Library/Caches/org.swift.swiftpm" 2>/dev/null || true
    ensure_xcode_clt
    printf '  %s[setup]%s Command Line Tools reinstalled — retrying build...\n' "${FG_G}" "${RST}"
    return 0
}

# ---------- Device helpers ----------

get_device_id() {
    local name="$1" type="$2" result
    result="$(SwitchAudioSource -a -t "${type}" -f json \
        | jq -r --arg name "${name}" --arg type "${type}" 'select(.type==$type and (.name | startswith($name))) | .id' \
        | head -n1)" || result=""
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
        SwitchAudioSource -i "${id}" >/dev/null 2>&1
    else
        SwitchAudioSource -i "${id}" -t input >/dev/null 2>&1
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
    builtin_id="$(SwitchAudioSource -a -t output -f json \
        | jq -r 'select(.type=="output" and (.name | test("Speakers$"))) | .id' \
        | head -n1)" || builtin_id=""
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
    if ! kill -0 "${pid}" 2>/dev/null; then
        rm -f "${AUDIOFX_PID_FILE}" "${AUDIOFX_READY_FILE}"
        return 1
    fi
    local command_line
    command_line="$(ps -p "${pid}" -o command= 2>/dev/null || true)"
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
        kill -USR1 "${running_pid}" 2>/dev/null || true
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
        nohup "${AUDIOFX_BIN}" --config "${AUDIOFX_CONFIG}" --verbose --monitor > "${AUDIOFX_LOG}" 2>&1 &
    local pid=$!
    printf '%d' "${pid}" > "${AUDIOFX_PID_FILE}"
    local attempt
    for ((attempt = 0; attempt < 150; attempt++)); do
        if [[ -f "${AUDIOFX_READY_FILE}" ]] && kill -0 "${pid}" 2>/dev/null; then
            printf '  %s[audiofx]%s Started (PID %d)\n' "${FG_G}" "${RST}" "${pid}"
            return 0
        fi
        kill -0 "${pid}" 2>/dev/null || break
        sleep 0.1
    done

    printf '  %s[audiofx]%s Startup did not reach ready state — check %s%s\n' \
        "${FG_R}" "${RST}" "${AUDIOFX_LOG}" "${RST}" >&2
    if kill -0 "${pid}" 2>/dev/null; then
        kill "${pid}" 2>/dev/null || true
        for ((attempt = 0; attempt < 30; attempt++)); do
            kill -0 "${pid}" 2>/dev/null || break
            sleep 0.1
        done
        kill -0 "${pid}" 2>/dev/null && kill -9 "${pid}" 2>/dev/null || true
    fi
    rm -f "${AUDIOFX_PID_FILE}" "${AUDIOFX_READY_FILE}"
    return 1
}

audiofx_stop() {
    [[ -f "${AUDIOFX_PID_FILE}" ]] || return 0
    local pid
    pid="$(<"${AUDIOFX_PID_FILE}")"
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
        kill "${pid}" 2>/dev/null || true
        local attempt
        for ((attempt = 0; attempt < 30; attempt++)); do
            kill -0 "${pid}" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "${pid}" 2>/dev/null; then
            printf '  %s[audiofx]%s Graceful shutdown timed out — forcing exit\n' "${FG_Y}" "${RST}" >&2
            kill -9 "${pid}" 2>/dev/null || true
        fi
        printf '  %s[audiofx]%s Stopped (PID %d)\n' "${FG_G}" "${RST}" "${pid}"
    fi
    rm -f "${AUDIOFX_PID_FILE}" "${AUDIOFX_READY_FILE}"
    return 0
}

# ---------- Commands ----------

cmd_start() {
    local bridge bridge_id mic_id
    bridge="$(config_value device input)"
    [[ -n "${bridge}" ]] || bridge="System Audio"
    if uses_native_capture; then
        if [[ -n "${MIC_DEVICE}" ]]; then
            ensure_tools
            mic_id="$(get_device_id "${MIC_DEVICE}" input)"
            [[ -n "${mic_id}" ]] && switch_device "${mic_id}" input
        fi
        audiofx_start
        print_status
        return 0
    fi
    ensure_blackhole
    bridge_id="$(get_device_id "${bridge}" output)"
    [[ -n "${bridge_id}" ]] || die "${bridge} not found among output devices" 3
    switch_device "${bridge_id}" output
    if [[ -n "${MIC_DEVICE}" ]]; then
        mic_id="$(get_device_id "${MIC_DEVICE}" input)"
        [[ -n "${mic_id}" ]] && switch_device "${mic_id}" input
    fi
    audiofx_start || { restore_output; return 1; }
    print_status
    return 0
}

cmd_stop() {
    audiofx_stop
    if ! uses_native_capture; then
        ensure_tools
        restore_output
    fi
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
    kill -HUP "${pid}" 2>/dev/null
    printf '  %s[audiofx]%s Sent SIGHUP to PID %d — config reloading\n' "${FG_G}" "${RST}" "${pid}"
    return 0
}

cmd_debug() {
    ensure_tools
    print_status
    printf '\n%s=== Available Devices ===%s\n' "${FG_C}" "${RST}"
    SwitchAudioSource -a -f json | jq -r '"\(.type): \(.name) (ID: \(.id))"' || true
    printf '\n%s=== audiofx ===%s\n' "${FG_C}" "${RST}"
    if audiofx_running; then
        local pid
        pid="$(<"${AUDIOFX_PID_FILE}")"
        printf '  PID: %s\n' "${pid}"
        ps -p "${pid}" -o pid,pcpu,rss,etime,command 2>/dev/null | tail -1
    else
        printf '  Not running\n'
    fi
    if [[ -f "${AUDIOFX_LOG}" ]]; then
        printf '\n%s=== Last 10 lines of audiofx log ===%s\n' "${FG_C}" "${RST}"
        tail -10 "${AUDIOFX_LOG}"
    fi
    return 0
}

print_status() {
    local in_name out_name
    if command -v SwitchAudioSource >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        in_name="$(get_current input)"
        out_name="$(get_current output)"
    else
        in_name="unchanged (native System Audio capture)"
        out_name="$(config_value device output)"
    fi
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
    local out_dir="${SCRIPT_DIR}/EQs"
    [[ -d "${out_dir}" ]] || mkdir -p "${out_dir}"
    local ts render_ts out
    ts="$(date +%y%m%d_%H%M)"
    render_ts="$(date +'%Y-%m-%d %H:%M:%S %Z')"
    out="${out_dir}/${ts}-eq.svg"
    awk -v RENDERED="${render_ts}" -v CONFIG_PATH="${config}" '
    function ln10()      { return 2.302585092994046 }
    function log10(x)    { return log(x) / ln10() }
    function sinh_fn(x)  { return (exp(x) - exp(-x)) / 2 }
    function asinh_fn(x) { return log(x + sqrt(x*x + 1)) }
    function trim(s)     { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function strip_q(s)  { sub(/^"/, "", s); sub(/"$/, "", s); return s }
    function xml_esc(s,  r, i, c) {
        r = ""
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (c == "&")       r = r "&amp;"
            else if (c == "<")  r = r "&lt;"
            else if (c == ">")  r = r "&gt;"
            else                r = r c
        }
        return r
    }
    function mag_db(f, fs, ftype, f0, g, bw,
                    omega0, A, sqrtA, sin0, cos0, alpha,
                    b0, b1, b2, a0, a1, a2,
                    omega, c1, s1, c2, s2, nr, ni, dr, di, m2) {
        if (f0 <= 0)      f0 = 1
        if (fs <= 0)      fs = 48000
        if (bw <= 0.001)  bw = 0.001
        omega0 = 2 * 3.141592653589793 * f0 / fs
        if (omega0 >= 3.141) omega0 = 3.141
        if (omega0 <= 1e-7)  omega0 = 1e-7
        sin0  = sin(omega0)
        cos0  = cos(omega0)
        A     = exp(g * ln10() / 40)
        alpha = sin0 * sinh_fn((log(2) / 2) * bw * omega0 / sin0)
        if (ftype == "parametric") {
            b0 = 1 + alpha*A; b1 = -2*cos0; b2 = 1 - alpha*A
            a0 = 1 + alpha/A; a1 = -2*cos0; a2 = 1 - alpha/A
        } else if (ftype == "low_shelf" || ftype == "resonant_low_shelf") {
            sqrtA = sqrt(A)
            b0 =  A * ((A+1) - (A-1)*cos0 + 2*sqrtA*alpha)
            b1 =  2*A * ((A-1) - (A+1)*cos0)
            b2 =  A * ((A+1) - (A-1)*cos0 - 2*sqrtA*alpha)
            a0 = (A+1) + (A-1)*cos0 + 2*sqrtA*alpha
            a1 = -2 * ((A-1) + (A+1)*cos0)
            a2 = (A+1) + (A-1)*cos0 - 2*sqrtA*alpha
        } else if (ftype == "high_shelf" || ftype == "resonant_high_shelf") {
            sqrtA = sqrt(A)
            b0 =  A * ((A+1) + (A-1)*cos0 + 2*sqrtA*alpha)
            b1 = -2*A * ((A-1) + (A+1)*cos0)
            b2 =  A * ((A+1) + (A-1)*cos0 - 2*sqrtA*alpha)
            a0 = (A+1) - (A-1)*cos0 + 2*sqrtA*alpha
            a1 =  2 * ((A-1) - (A+1)*cos0)
            a2 = (A+1) - (A-1)*cos0 - 2*sqrtA*alpha
        } else if (ftype == "low_pass" || ftype == "resonant_low_pass") {
            b0 = (1 - cos0) / 2; b1 = 1 - cos0; b2 = (1 - cos0) / 2
            a0 = 1 + alpha;      a1 = -2*cos0; a2 = 1 - alpha
        } else if (ftype == "high_pass" || ftype == "resonant_high_pass") {
            b0 = (1 + cos0) / 2; b1 = -(1 + cos0); b2 = (1 + cos0) / 2
            a0 = 1 + alpha;      a1 = -2*cos0;     a2 = 1 - alpha
        } else if (ftype == "band_pass") {
            b0 = alpha;    b1 = 0;       b2 = -alpha
            a0 = 1 + alpha; a1 = -2*cos0; a2 = 1 - alpha
        } else if (ftype == "band_stop") {
            b0 = 1;        b1 = -2*cos0; b2 = 1
            a0 = 1 + alpha; a1 = -2*cos0; a2 = 1 - alpha
        } else {
            return 0
        }
        omega = 2 * 3.141592653589793 * f / fs
        if (omega >= 3.141) omega = 3.141
        c1 = cos(omega);  s1 = -sin(omega)
        c2 = cos(2*omega); s2 = -sin(2*omega)
        nr = b0 + b1*c1 + b2*c2
        ni =      b1*s1 + b2*s2
        dr = a0 + a1*c1 + a2*c2
        di =      a1*s1 + a2*s2
        m2 = (nr*nr + ni*ni) / (dr*dr + di*di)
        if (m2 <= 1e-24) return -120
        return 10 * log(m2) / ln10()
    }
    BEGIN {
        section      = ""
        bands        = 0
        preamp_gain  = 0
        SR           = 48000
        hp_en = 0; hp_f = 20;    hp_r = 0
        lp_en = 0; lp_f = 20000; lp_r = 0
    }
    { sub(/#.*$/, "") }
    /^[ \t]*\[\[eq\.band\]\]/ {
        bands++
        section = "band"
        btype[bands] = "parametric"
        bfreq[bands] = 1000
        bgain[bands] = 0
        bbw[bands]   = 1.0
        next
    }
    /^[ \t]*\[device\]/              { section = "device"; next }
    /^[ \t]*\[preamp\]/               { section = "preamp"; next }
    /^[ \t]*\[effects\.high_pass\]/   { section = "hp";     next }
    /^[ \t]*\[effects\.low_pass\]/    { section = "lp";     next }
    /^[ \t]*\[/                       { section = "other";  next }
    /=/ {
        eqpos = index($0, "=")
        if (eqpos == 0) next
        key = trim(substr($0, 1, eqpos - 1))
        val = trim(substr($0, eqpos + 1))
        val = strip_q(val)
        if      (section == "device" && key == "sample_rate")   SR = val + 0
        else if (section == "preamp" && key == "gain_db")       preamp_gain = val + 0
        else if (section == "hp") {
            if      (key == "enabled")          hp_en = (val == "true") ? 1 : 0
            else if (key == "cutoff_frequency") hp_f  = val + 0
            else if (key == "resonance")        hp_r  = val + 0
        } else if (section == "lp") {
            if      (key == "enabled")          lp_en = (val == "true") ? 1 : 0
            else if (key == "cutoff_frequency") lp_f  = val + 0
            else if (key == "resonance")        lp_r  = val + 0
        } else if (section == "band") {
            if      (key == "type")      btype[bands] = val
            else if (key == "frequency") bfreq[bands] = val + 0
            else if (key == "gain_db")   bgain[bands] = val + 0
            else if (key == "bandwidth") bbw[bands]   = val + 0
        }
        next
    }
    END {
        fs = (SR > 0) ? SR : 48000
        # Convert AUFilter resonance (dB) to an equivalent octave bandwidth:
        # Q = 10^(res/20); alpha = sin0*sinh((ln2/2)*bw*w0/sin0) = sin0/(2Q)
        # => bw ~ (2/ln2) * asinh(1/(2Q))
        hp_q  = exp(hp_r * ln10() / 20)
        lp_q  = exp(lp_r * ln10() / 20)
        hp_bw = (2.0 / log(2)) * asinh_fn(1.0 / (2.0 * hp_q))
        lp_bw = (2.0 / log(2)) * asinh_fn(1.0 / (2.0 * lp_q))
        if (hp_bw <= 0.05) hp_bw = 0.05
        if (lp_bw <= 0.05) lp_bw = 0.05
        # Layout
        W        = 1000
        ML       = 90; MR = 40; MT = 40
        plot_w   = W - ML - MR
        plot_h   = 420
        line_h   = 15
        p_start  = MT + plot_h + 45
        p_lines  = bands + 5
        H        = p_start + p_lines * line_h + 25
        # Log-frequency axis 20 Hz .. 20 kHz
        f_min  = 20.0; f_max = 20000.0
        lf_min = log10(f_min); lf_max = log10(f_max)
        # Sample composite response
        N = 600
        max_d = -1e9; min_d = 1e9
        for (i = 0; i <= N; i++) {
            t  = i / N
            lf = lf_min + (lf_max - lf_min) * t
            ff = exp(lf * ln10())
            freq[i] = ff
            total = preamp_gain
            for (b = 1; b <= bands; b++)
                total += mag_db(ff, fs, btype[b], bfreq[b], bgain[b], bbw[b])
            if (hp_en) total += mag_db(ff, fs, "high_pass", hp_f, 0, hp_bw)
            if (lp_en) total += mag_db(ff, fs, "low_pass",  lp_f, 0, lp_bw)
            sum_db[i] = total
            if (total > max_d) max_d = total
            if (total < min_d) min_d = total
        }
        # Y range rounded outward to nearest 6 dB, minimum +/-12 dB window
        db_top = max_d + 3
        db_bot = min_d - 3
        if (db_top < 12)  db_top =  12
        if (db_bot > -12) db_bot = -12
        db_top = 6 * int((db_top + 5.999) / 6)
        if (db_bot > 0) db_bot = 0
        db_bot = -6 * int((-db_bot + 5.999) / 6)
        print "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        printf "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">\n", W, H, W, H
        print "<style>"
        print "  .bg{fill:#15161b;}"
        print "  .plotbg{fill:#1c1e26;}"
        print "  .grid{stroke:#2b2e3a;stroke-width:1;}"
        print "  .gridmin{stroke:#23252f;stroke-width:1;}"
        print "  .zero{stroke:#5a6078;stroke-width:1;stroke-dasharray:4,3;}"
        print "  .tick{fill:#9096a8;font-family:Menlo,Consolas,monospace;font-size:11px;}"
        print "  .band{fill:none;stroke:#4a90e2;stroke-width:1;stroke-opacity:0.35;}"
        print "  .filt{fill:none;stroke:#7ed321;stroke-width:1;stroke-opacity:0.45;stroke-dasharray:5,3;}"
        print "  .total{fill:none;stroke:#f5a623;stroke-width:2.2;stroke-linejoin:round;}"
        print "  .title{fill:#e6e8ef;font-family:Menlo,Consolas,monospace;font-size:14px;font-weight:bold;}"
        print "  .subtitle{fill:#9096a8;font-family:Menlo,Consolas,monospace;font-size:11px;}"
        print "  .param{fill:#c8ccd8;font-family:Menlo,Consolas,monospace;font-size:11px;}"
        print "  .plabel{fill:#f5a623;font-family:Menlo,Consolas,monospace;font-size:11px;font-weight:bold;}"
        print "  .axis{stroke:#4a4d5c;stroke-width:1;fill:none;}"
        print "</style>"
        printf "<rect class=\"bg\" width=\"%d\" height=\"%d\"/>\n", W, H
        printf "<rect class=\"plotbg\" x=\"%d\" y=\"%d\" width=\"%d\" height=\"%d\"/>\n", ML, MT, plot_w, plot_h
        printf "<text class=\"title\" x=\"%d\" y=\"%d\">audiofx EQ response  fs=%d Hz  %d bands</text>\n", ML, MT - 18, fs, bands
        printf "<text class=\"subtitle\" x=\"%d\" y=\"%d\">%s</text>\n", ML + plot_w, MT - 18, xml_esc(RENDERED)
        # Minor vertical gridlines (every integer multiple in each decade)
        for (dec = 1; dec <= 4; dec++) {
            base = 10 ^ dec
            for (mul = 2; mul <= 9; mul++) {
                ff = base * mul
                if (ff < f_min || ff > f_max) continue
                xx = ML + plot_w * (log10(ff) - lf_min) / (lf_max - lf_min)
                printf "<line class=\"gridmin\" x1=\"%.2f\" y1=\"%d\" x2=\"%.2f\" y2=\"%d\"/>\n", xx, MT, xx, MT + plot_h
            }
        }
        # Major vertical gridlines
        n_major = split("20 50 100 200 500 1000 2000 5000 10000 20000", vt, " ")
        split("20 50 100 200 500 1k 2k 5k 10k 20k",                       vl, " ")
        for (i = 1; i <= n_major; i++) {
            ff = vt[i] + 0
            xx = ML + plot_w * (log10(ff) - lf_min) / (lf_max - lf_min)
            printf "<line class=\"grid\" x1=\"%.2f\" y1=\"%d\" x2=\"%.2f\" y2=\"%d\"/>\n", xx, MT, xx, MT + plot_h
            printf "<text class=\"tick\" x=\"%.2f\" y=\"%d\" text-anchor=\"middle\">%s</text>\n", xx, MT + plot_h + 16, vl[i]
        }
        printf "<text class=\"tick\" x=\"%d\" y=\"%d\" text-anchor=\"middle\">Frequency (Hz)</text>\n", ML + plot_w/2, MT + plot_h + 34
        # Horizontal gridlines every 6 dB
        for (d = db_bot; d <= db_top; d += 6) {
            yy  = MT + plot_h * (db_top - d) / (db_top - db_bot)
            cls = (d == 0) ? "zero" : "grid"
            printf "<line class=\"%s\" x1=\"%d\" y1=\"%.2f\" x2=\"%d\" y2=\"%.2f\"/>\n", cls, ML, yy, ML + plot_w, yy
            printf "<text class=\"tick\" x=\"%d\" y=\"%.2f\" text-anchor=\"end\">%+d dB</text>\n", ML - 8, yy + 4, d
        }
        # Individual band curves
        for (b = 1; b <= bands; b++) {
            pts = ""
            for (i = 0; i <= N; i++) {
                xx = ML + plot_w * i / N
                dd = mag_db(freq[i], fs, btype[b], bfreq[b], bgain[b], bbw[b])
                yy = MT + plot_h * (db_top - dd) / (db_top - db_bot)
                if (yy < MT)           yy = MT
                if (yy > MT + plot_h)  yy = MT + plot_h
                pts = pts sprintf("%.2f,%.2f ", xx, yy)
            }
            printf "<polyline class=\"band\" points=\"%s\"/>\n", pts
        }
        # HP / LP individual curves
        if (hp_en) {
            pts = ""
            for (i = 0; i <= N; i++) {
                xx = ML + plot_w * i / N
                dd = mag_db(freq[i], fs, "high_pass", hp_f, 0, hp_bw)
                yy = MT + plot_h * (db_top - dd) / (db_top - db_bot)
                if (yy < MT)           yy = MT
                if (yy > MT + plot_h)  yy = MT + plot_h
                pts = pts sprintf("%.2f,%.2f ", xx, yy)
            }
            printf "<polyline class=\"filt\" points=\"%s\"/>\n", pts
        }
        if (lp_en) {
            pts = ""
            for (i = 0; i <= N; i++) {
                xx = ML + plot_w * i / N
                dd = mag_db(freq[i], fs, "low_pass", lp_f, 0, lp_bw)
                yy = MT + plot_h * (db_top - dd) / (db_top - db_bot)
                if (yy < MT)           yy = MT
                if (yy > MT + plot_h)  yy = MT + plot_h
                pts = pts sprintf("%.2f,%.2f ", xx, yy)
            }
            printf "<polyline class=\"filt\" points=\"%s\"/>\n", pts
        }
        # Composite curve
        pts = ""
        for (i = 0; i <= N; i++) {
            xx = ML + plot_w * i / N
            dd = sum_db[i]
            yy = MT + plot_h * (db_top - dd) / (db_top - db_bot)
            if (yy < MT)           yy = MT
            if (yy > MT + plot_h)  yy = MT + plot_h
            pts = pts sprintf("%.2f,%.2f ", xx, yy)
        }
        printf "<polyline class=\"total\" points=\"%s\"/>\n", pts
        # Band labels at each band centre frequency along the top of plot
        for (b = 1; b <= bands; b++) {
            if (bfreq[b] < f_min || bfreq[b] > f_max) continue
            xx = ML + plot_w * (log10(bfreq[b]) - lf_min) / (lf_max - lf_min)
            printf "<line class=\"gridmin\" x1=\"%.2f\" y1=\"%d\" x2=\"%.2f\" y2=\"%d\" stroke=\"#f5a623\" stroke-opacity=\"0.4\"/>\n", xx, MT, xx, MT + plot_h
            printf "<text class=\"plabel\" x=\"%.2f\" y=\"%d\" text-anchor=\"middle\">%d</text>\n", xx, MT - 4, b
        }
        # Plot border
        printf "<rect class=\"axis\" x=\"%d\" y=\"%d\" width=\"%d\" height=\"%d\"/>\n", ML, MT, plot_w, plot_h
        # Parameter block
        yy = p_start
        printf "<text class=\"param\" x=\"%d\" y=\"%d\">Preamp:     %+7.2f dB</text>\n", ML, yy, preamp_gain
        yy += line_h
        for (b = 1; b <= bands; b++) {
            printf "<text class=\"param\" x=\"%d\" y=\"%d\">Band %d:     %-22s f=%9.2f Hz   gain=%+7.2f dB   BW=%6.3f oct</text>\n", ML, yy, b, xml_esc(btype[b]), bfreq[b], bgain[b], bbw[b]
            yy += line_h
        }
        hp_s = hp_en ? "enabled " : "disabled"
        lp_s = lp_en ? "enabled " : "disabled"
        printf "<text class=\"param\" x=\"%d\" y=\"%d\">High-pass:  %s   cutoff=%9.2f Hz   resonance=%+6.2f dB</text>\n", ML, yy, hp_s, hp_f, hp_r
        yy += line_h
        printf "<text class=\"param\" x=\"%d\" y=\"%d\">Low-pass:   %s   cutoff=%9.2f Hz   resonance=%+6.2f dB</text>\n", ML, yy, lp_s, lp_f, lp_r
        yy += line_h
        printf "<text class=\"param\" x=\"%d\" y=\"%d\">Config:     %s</text>\n", ML, yy, xml_esc(CONFIG_PATH)
        yy += line_h
        printf "<text class=\"param\" x=\"%d\" y=\"%d\">Rendered:   %s</text>\n", ML, yy, xml_esc(RENDERED)
        print "</svg>"
    }
    ' "${config}" > "${out}.tmp" 2> "${out_dir}/.render.err" || {
        rm -f "${out}.tmp"
        printf '  %s[eq-svg]%s Render failed (see %s/.render.err)\n' "${FG_Y}" "${RST}" "${out_dir}" >&2
        return 0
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
        start)          cmd_start || rc=$? ;;
        stop)           cmd_stop || rc=$? ;;
        restart)        cmd_stop || rc=$?; cmd_start || rc=$? ;;
        levels)         cmd_levels || rc=$? ;;
        reload)         cmd_reload || rc=$? ;;
        eq-svg)         render_eq_svg || rc=$? ;;
        debug)          cmd_debug || rc=$? ;;
        help|-h|--help) usage ;;
        *)              print_status || rc=$? ;;
    esac
    return "${rc}"
}
main "$@"
