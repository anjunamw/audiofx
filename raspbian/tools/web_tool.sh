#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

WEB_TOOLS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly WEB_TOOLS_DIR
if [[ ! -r "${WEB_TOOLS_DIR}/connection.sh" ]]; then
    printf 'Deployment connection library is absent\n' >&2
    exit 1
fi
source "${WEB_TOOLS_DIR}/connection.sh"
readonly WEB_DIR="${RASPBIAN_ROOT}/.work/web"
export RASPBIAN_ROOT
export npm_config_cache="${RASPBIAN_ROOT}/.work/npm"
export PLAYWRIGHT_BROWSERS_PATH="${RASPBIAN_ROOT}/.work/browsers"
declare rpi_host script
rpi_host="$(read_setting RPI_IP)"
export AUDIOFX_URL="http://${rpi_host}:8080/"
export AUDIOFX_MEASUREMENT="${RASPBIAN_ROOT}/.work/reports/measurement-${rpi_host}.json"
mkdir -p "${WEB_DIR}/tools" "${RASPBIAN_ROOT}/.work/reports"
if [[ ! -d "${WEB_DIR}/node_modules" ]]; then
    bash "${WEB_TOOLS_DIR}/build_web.sh"
fi
case "${1:?Select inspect or measure}" in
inspect)
    script=web_check.ts
    cd -- "${WEB_DIR}"
    npm exec -- playwright install chromium
    ;;
measure)
    script=measure.ts
    ;;
*)
    fail 'Select inspect or measure'
    ;;
esac
cp "${WEB_TOOLS_DIR}/${script}" "${WEB_DIR}/tools/${script}"
exec node "${WEB_DIR}/tools/${script}"
