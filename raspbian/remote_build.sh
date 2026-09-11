#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

SOURCE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SOURCE_DIR
readonly BUILD_USER="${1}"
readonly RELEASE_DIR="${SOURCE_DIR}/.work/release"
readonly CACHE_DIR="${SOURCE_DIR}/../../cargo"
if [[ ! "${BUILD_USER}" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]]; then
    printf 'Invalid build user\n' >&2
    exit 1
fi
apt-get update
env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends cargo rustc build-essential pkg-config libclang-dev
runuser -u "${BUILD_USER}" -- env "CARGO_HOME=${CACHE_DIR}" \
    cargo build --locked --release --manifest-path "${SOURCE_DIR}/Cargo.toml"
install -d -m 755 "${RELEASE_DIR}/system"
install -m 755 "${SOURCE_DIR}/target/release/audiofx-pi" "${RELEASE_DIR}/audiofx-pi"
install -m 755 "${SOURCE_DIR}/install.sh" "${SOURCE_DIR}/usb_gadget.sh" "${RELEASE_DIR}/"
install -m 644 "${SOURCE_DIR}/../config.toml" "${RELEASE_DIR}/config.toml"
install -m 644 "${SOURCE_DIR}/system/"* "${RELEASE_DIR}/system/"
tar -czf "${SOURCE_DIR}/audiofx-pi-aarch64.tar.gz" -C "${RELEASE_DIR}" .
bash "${RELEASE_DIR}/install.sh"
sha256sum "${SOURCE_DIR}/audiofx-pi-aarch64.tar.gz"
