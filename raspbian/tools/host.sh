#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

HOST_TOOLS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly HOST_TOOLS_DIR
if [[ ! -r "${HOST_TOOLS_DIR}/connection.sh" ]]; then
    printf 'Deployment connection library is absent\n' >&2
    exit 1
fi
source "${HOST_TOOLS_DIR}/connection.sh"
initialize_connection
declare rpi_host action
rpi_host="$(read_setting RPI_IP)"
action="${1:-status}"
readonly REPORT_DIR="${RASPBIAN_ROOT}/.work/reports/${rpi_host}"
readonly BASE_URL="http://${rpi_host}:8080"
mkdir -p "${REPORT_DIR}"

api_action() {
    local endpoint="${1}" payload="${2}"
    if ! curl --fail-with-body --silent --show-error --connect-timeout 10 --max-time 30 \
        --header 'Content-Type: application/json' --data-binary "${payload}" \
        "${BASE_URL}/api/${endpoint}" --output "${REPORT_DIR}/action.json"; then
        cat "${REPORT_DIR}/action.json" >&2
        return 1
    fi
}

case "${action}" in
probe)
    exec ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" 'bash -s' <"${HOST_TOOLS_DIR}/probe_host.sh"
    ;;
status)
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" 'bash -s' <"${HOST_TOOLS_DIR}/status_host.sh"
    ;;
start | stop | save | reload)
    api_action "${action}" '{}'
    ;;
restart)
    api_action stop '{}'
    api_action start '{}'
    ;;
rate)
    declare requested_rate="${2:?Provide a sample rate in Hz}"
    [[ "${requested_rate}" =~ ^[0-9]+$ ]] || fail 'Sample rate must be an integer'
    jq -n --argjson rate "${requested_rate}" '{path:["device","sample_rate"],value:$rate}' >"${REPORT_DIR}/request.json"
    api_action edit "@${REPORT_DIR}/request.json"
    ;;
load-profile)
    jq -n --rawfile source "${RASPBIAN_ROOT}/config.toml" '{source:$source}' >"${REPORT_DIR}/request.json"
    api_action import "@${REPORT_DIR}/request.json"
    api_action save '{}'
    curl --fail --silent --show-error --connect-timeout 10 --max-time 30 \
        "${BASE_URL}/api/export" --output "${REPORT_DIR}/export.toml"
    cmp "${RASPBIAN_ROOT}/config.toml" "${REPORT_DIR}/export.toml"
    ;;
reboot)
    api_action save '{}'
    run_privileged 'systemd-run --unit=audiofx-reboot --on-active=3s --collect /usr/bin/systemctl reboot'
    exit 0
    ;;
*)
    fail "Unknown host action: ${action}"
    ;;
esac
curl --fail --silent --show-error --connect-timeout 10 --max-time 30 \
    "${BASE_URL}/api/state" --output "${REPORT_DIR}/state.json"
jq '{running,error,monitoring_only,sample_rate:.snapshot.sample_rate,input:.snapshot.input,output:.snapshot.output,processing_load:.snapshot.processing_load,output_clips:.snapshot.output_clips,frames_processed:.snapshot.frames_processed,stages:(.snapshot.stages|length)}' "${REPORT_DIR}/state.json"
