#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

HOST_SOURCE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly HOST_SOURCE_DIR
readonly BUILD_USER="${1}"
export CARGO_HOME="${HOST_SOURCE_DIR}/.work/cargo"
if [[ ! "${BUILD_USER}" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]]; then
    printf 'Invalid build user\n' >&2
    exit 1
fi

sudo -n apt-get update
sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    cargo rustc build-essential pkg-config libasound2-dev
rustc --version
cargo --version
runuser -u "${BUILD_USER}" -- env "CARGO_HOME=${CARGO_HOME}" \
    cargo test --locked --release --manifest-path "${HOST_SOURCE_DIR}/Cargo.toml"
printf 'Native Raspberry Pi DSP validation completed successfully\n'
