#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

SIGNAL_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SIGNAL_DIR
if [[ ! -r "${SIGNAL_DIR}/inspect.sh" ]]; then
    printf 'inspect.sh is absent or unreadable\n' >&2
    exit 1
fi
source "${SIGNAL_DIR}/inspect.sh"
declare rpi_host base_url
rpi_host="$(read_setting RPI_IP)"
base_url="http://${rpi_host}:8080"
mkdir -p "${SIGNAL_DIR}/.work"

case "${1:-report}" in
start)
    curl --fail --silent --show-error "${base_url}/api/config" --output "${SIGNAL_DIR}/.work/signal-config.json"
    curl --fail --silent --show-error "${base_url}/api/state" --output "${SIGNAL_DIR}/.work/signal-state.json"
    jq '.routing' "${SIGNAL_DIR}/.work/signal-config.json" >"${SIGNAL_DIR}/.work/signal-routing.json"
    curl --fail --silent --show-error --header 'Content-Type: application/json' \
        --data '{"input":"audiofx_airplay","output":"null"}' \
        "${base_url}/api/routing" --output "${SIGNAL_DIR}/.work/signal-action.json"
    curl --fail --silent --show-error --header 'Content-Type: application/json' --data '{}' \
        "${base_url}/api/start" --output "${SIGNAL_DIR}/.work/signal-action.json"
    printf 'Live AirPlay DSP observation started; physical output is temporarily disconnected\n'
    ;;
report)
    curl --fail --silent --show-error "${base_url}/api/state" --output "${SIGNAL_DIR}/.work/signal-readback.json"
    jq '{running,error,input:.snapshot.input,output:.snapshot.output,frames:.snapshot.frames_processed,load:.snapshot.processing_load,stages:[.snapshot.stages[]|{id,input:.input.rms_db,output:.output.rms_db}]}' "${SIGNAL_DIR}/.work/signal-readback.json"
    if [[ -f "${SIGNAL_DIR}/.work/signal-routing.json" ]]; then
        curl --fail --silent --show-error --header 'Content-Type: application/json' --data '{}' \
            "${base_url}/api/stop" --output "${SIGNAL_DIR}/.work/signal-action.json"
        curl --fail --silent --show-error --header 'Content-Type: application/json' \
            --data-binary "@${SIGNAL_DIR}/.work/signal-routing.json" \
            "${base_url}/api/routing" --output "${SIGNAL_DIR}/.work/signal-action.json"
        jq '{routing}' "${SIGNAL_DIR}/.work/signal-action.json"
    fi
    ;;
*)
    printf 'Use start or report\n' >&2
    exit 1
    ;;
esac
