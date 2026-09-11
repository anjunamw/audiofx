#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

RASPBIAN_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly RASPBIAN_ROOT
readonly BUILD_USER="${1}"
readonly RELEASE_DIR="${RASPBIAN_ROOT}/.work/release"
BUILD_CACHE_ROOT="$(cd -- "${RASPBIAN_ROOT}/../.." && pwd)"
readonly BUILD_CACHE_ROOT
readonly CACHE_DIR="${BUILD_CACHE_ROOT}/cargo"
readonly TARGET_DIR="${BUILD_CACHE_ROOT}/cargo-target"
readonly RUST_OPTIONS="--remap-path-prefix=${BUILD_CACHE_ROOT}=audiofx-build"$'\x1f'"--remap-path-prefix=${CACHE_DIR}=cargo"
if [[ ! "${BUILD_USER}" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]]; then
    printf 'Invalid build user\n' >&2
    exit 1
fi
apt-get update
env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends cargo rustc build-essential pkg-config libclang-dev
runuser -u "${BUILD_USER}" -- env "CARGO_HOME=${CACHE_DIR}" "CARGO_TARGET_DIR=${TARGET_DIR}" "CARGO_ENCODED_RUSTFLAGS=${RUST_OPTIONS}" \
    cargo build --locked --release --manifest-path "${RASPBIAN_ROOT}/Cargo.toml"
install -d -m 755 "${RELEASE_DIR}/system"
install -m 755 "${TARGET_DIR}/release/audiofx-pi" "${RELEASE_DIR}/audiofx-pi"
install -m 755 "${RASPBIAN_ROOT}/tools/install.sh" "${RASPBIAN_ROOT}/tools/usb_gadget.sh" "${RELEASE_DIR}/"
install -m 644 "${RASPBIAN_ROOT}/../config.toml" "${RELEASE_DIR}/config.toml"
install -m 644 "${RASPBIAN_ROOT}/tools/system/"* "${RELEASE_DIR}/system/"
tar -czf "${RASPBIAN_ROOT}/audiofx-pi-aarch64.tar.gz" -C "${RELEASE_DIR}" .
sha256sum "${RASPBIAN_ROOT}/audiofx-pi-aarch64.tar.gz"
