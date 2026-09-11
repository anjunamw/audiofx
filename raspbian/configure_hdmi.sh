#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

ROUTE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly ROUTE_DIR
if [[ ! -r "${ROUTE_DIR}/inspect.sh" ]]; then
    printf 'inspect.sh is absent or unreadable\n' >&2
    exit 1
fi
source "${ROUTE_DIR}/inspect.sh"
declare rpi_host
rpi_host="$(read_setting RPI_IP)"
mkdir -p "${ROUTE_DIR}/.work"
curl --fail --silent --show-error --header 'Content-Type: application/json' \
    --data '{"input":"audiofx_airplay","output":"plughw:CARD=vc4hdmi0,DEV=0"}' \
    --output "${ROUTE_DIR}/.work/hdmi-selection.json" \
    "http://${rpi_host}:8080/api/routing"
curl --fail --silent --show-error --output "${ROUTE_DIR}/.work/hdmi-readback.json" \
    "http://${rpi_host}:8080/api/config"
jq -e '.routing == {input:"audiofx_airplay",output:"plughw:CARD=vc4hdmi0,DEV=0"}' "${ROUTE_DIR}/.work/hdmi-readback.json"
jq '{routing,dirty}' "${ROUTE_DIR}/.work/hdmi-readback.json"
