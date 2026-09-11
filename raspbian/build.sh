#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

BUILD_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly BUILD_DIR
export CARGO_HOME="${BUILD_DIR}/.work/cargo"
export npm_config_cache="${BUILD_DIR}/.work/npm"
for dependency in npm cargo; do
    if ! command -v "${dependency}" >/dev/null; then
        printf 'Required build command is absent: %s\n' "${dependency}" >&2
        exit 1
    fi
done
cd -- "${BUILD_DIR}"
if [[ -f "${BUILD_DIR}/package-lock.json" ]]; then
    npm ci
else
    npm install
fi
npm run build
cargo build --release --manifest-path "${BUILD_DIR}/Cargo.toml"
printf 'Deployable executable built: %s\n' "${BUILD_DIR}/target/release/audiofx-pi"
