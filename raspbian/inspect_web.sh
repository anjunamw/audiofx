#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

WEB_INSPECTION_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly WEB_INSPECTION_DIR
if [[ ! -r "${WEB_INSPECTION_DIR}/inspect.sh" ]]; then
    printf 'inspect.sh is absent or unreadable\n' >&2
    exit 1
fi
source "${WEB_INSPECTION_DIR}/inspect.sh"
export npm_config_cache="${WEB_INSPECTION_DIR}/.work/npm"
export PLAYWRIGHT_BROWSERS_PATH="${WEB_INSPECTION_DIR}/.work/browsers"
cd -- "${WEB_INSPECTION_DIR}"
if [[ ! -x "${WEB_INSPECTION_DIR}/node_modules/.bin/playwright" ]]; then
    npm install --save-dev --save-exact playwright
fi
declare rpi_host
rpi_host="$(read_setting RPI_IP)"
export AUDIOFX_URL="http://${rpi_host}:8080/"
node "${WEB_INSPECTION_DIR}/inspect_web.ts"
