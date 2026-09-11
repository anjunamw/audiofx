#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

VALIDATION_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly VALIDATION_DIR
export CARGO_HOME="${VALIDATION_DIR}/.work/cargo"

for dependency in cargo shellcheck shfmt; do
    if ! command -v "${dependency}" >/dev/null; then
        printf 'Required validation command is absent: %s\n' "${dependency}" >&2
        exit 1
    fi
done

for script in "${VALIDATION_DIR}"/*.sh; do
    bash -n "${script}"
done
shellcheck -x -P "${VALIDATION_DIR}" "${VALIDATION_DIR}"/*.sh
shfmt -d -i 4 "${VALIDATION_DIR}"/*.sh
cargo fmt --manifest-path "${VALIDATION_DIR}/Cargo.toml" --check
cargo check --locked --manifest-path "${VALIDATION_DIR}/Cargo.toml" --all-targets
cargo clippy --locked --manifest-path "${VALIDATION_DIR}/Cargo.toml" --all-targets -- -D warnings
cargo test --locked --manifest-path "${VALIDATION_DIR}/Cargo.toml"
cargo build --locked --release --manifest-path "${VALIDATION_DIR}/Cargo.toml"
printf 'Validation completed successfully\n'
