#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

TOOLS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly TOOLS_DIR
readonly RASPBIAN_ROOT="${TOOLS_DIR}/.."
readonly WEB_SOURCE_DIR="${RASPBIAN_ROOT}/Sources/web"
readonly WEB_DIR="${RASPBIAN_ROOT}/.work/web"
export npm_config_cache="${RASPBIAN_ROOT}/.work/npm"
if ! command -v npm >/dev/null; then
    printf 'Node.js 22.18+ and npm are required to build browser assets\n' >&2
    exit 1
fi
mkdir -p "${WEB_DIR}/tools"
for source_file in package.json package-lock.json tsconfig.json tsconfig.tools.json app.ts visualization.ts; do
    cp "${WEB_SOURCE_DIR}/${source_file}" "${WEB_DIR}/${source_file}"
done
cp "${TOOLS_DIR}/web_check.ts" "${TOOLS_DIR}/measure.ts" "${WEB_DIR}/tools/"
cd -- "${WEB_DIR}"
npm ci
npm run build
