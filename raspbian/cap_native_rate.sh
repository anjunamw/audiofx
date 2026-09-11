#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

CAP_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly CAP_DIR
if [[ ! -r "${CAP_DIR}/inspect.sh" ]]; then
    printf 'inspect.sh is absent or unreadable\n' >&2
    exit 1
fi
source "${CAP_DIR}/inspect.sh"
declare rpi_host base_url
rpi_host="$(read_setting RPI_IP)"
base_url="http://${rpi_host}:8080"
curl --fail --silent --show-error "${base_url}/api/config" --output "${CAP_DIR}/.work/rate-before.json"
curl --fail --silent --show-error "${base_url}/api/state" --output "${CAP_DIR}/.work/rate-state-before.json"
if jq -e '.routing.output | test("vc4hdmi|^default$|^sysdefault$")' "${CAP_DIR}/.work/rate-before.json" >/dev/null; then
    if jq -e '.config.device.sample_rate > 192000' "${CAP_DIR}/.work/rate-before.json" >/dev/null; then
        curl --fail --silent --show-error --header 'Content-Type: application/json' --data '{}' \
            "${base_url}/api/stop" --output "${CAP_DIR}/.work/rate-action.json"
        curl --fail --silent --show-error --header 'Content-Type: application/json' \
            --data '{"path":["device","sample_rate"],"value":192000}' \
            "${base_url}/api/edit" --output "${CAP_DIR}/.work/rate-action.json"
        if jq -e '.running' "${CAP_DIR}/.work/rate-state-before.json" >/dev/null; then
            curl --fail --silent --show-error --header 'Content-Type: application/json' --data '{}' \
                "${base_url}/api/start" --output "${CAP_DIR}/.work/rate-action.json"
        fi
    fi
fi
curl --fail --silent --show-error "${base_url}/api/state" --output "${CAP_DIR}/.work/rate-readback.json"
jq '{running,monitoring_only,error,sample_rate:.snapshot.sample_rate,input:.snapshot.input}' "${CAP_DIR}/.work/rate-readback.json"
