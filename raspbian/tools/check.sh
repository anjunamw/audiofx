#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

RASPBIAN_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly RASPBIAN_ROOT
export CARGO_HOME="${RASPBIAN_ROOT}/.work/cargo"
export CARGO_TARGET_DIR="${RASPBIAN_ROOT}/.build"

for dependency in cargo shellcheck shfmt; do
    if ! command -v "${dependency}" >/dev/null; then
        printf 'Required validation command is absent: %s\n' "${dependency}" >&2
        exit 1
    fi
done

bash "${RASPBIAN_ROOT}/tools/build_web.sh"
for script in "${RASPBIAN_ROOT}"/*.sh "${RASPBIAN_ROOT}/tools/"*.sh; do
    bash -n "${script}"
done
shellcheck -x -P "${RASPBIAN_ROOT}:${RASPBIAN_ROOT}/tools" "${RASPBIAN_ROOT}"/*.sh "${RASPBIAN_ROOT}/tools/"*.sh
shfmt -d -i 4 "${RASPBIAN_ROOT}"/*.sh "${RASPBIAN_ROOT}/tools/"*.sh
cargo fmt --manifest-path "${RASPBIAN_ROOT}/Cargo.toml" --check
cargo check --locked --manifest-path "${RASPBIAN_ROOT}/Cargo.toml" --all-targets
cargo clippy --locked --manifest-path "${RASPBIAN_ROOT}/Cargo.toml" --all-targets -- -D warnings
cargo test --locked --manifest-path "${RASPBIAN_ROOT}/Cargo.toml"
cargo build --locked --release --manifest-path "${RASPBIAN_ROOT}/Cargo.toml"
printf 'Validation completed successfully\n'
