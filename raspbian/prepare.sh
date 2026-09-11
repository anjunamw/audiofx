#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

PREPARE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PREPARE_DIR
if [[ ! -r "${PREPARE_DIR}/inspect.sh" ]]; then
    printf 'inspect.sh is absent or unreadable\n' >&2
    exit 1
fi
source "${PREPARE_DIR}/inspect.sh"

prepare_host() {
    local repository archive archive_hash archive_name dependency secret remote_script
    for dependency in tar scp ssh; do
        if ! command -v "${dependency}" >/dev/null; then
            fail "Required command is absent: ${dependency}"
        fi
    done
    initialize_connection
    repository="$(cd -- "${PREPARE_DIR}/.." && pwd)"
    archive="${PREPARE_DIR}/.work/prepare.tar.gz"
    COPYFILE_DISABLE=1 tar --format=ustar -czf "${archive}" -C "${repository}" \
        config.toml raspbian/Cargo.toml raspbian/Cargo.lock raspbian/src raspbian/tests raspbian/prepare_host.sh
    archive_hash="$(shasum -a 256 "${archive}" | cut -c 1-64)"
    archive_name="audiofx-prepare-${archive_hash}.tar.gz"
    tar -tzf "${archive}"
    scp "${SSH_OPTIONS[@]}" "${archive}" "${SSH_TARGET}:${archive_name}"
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" "bash -s -- '${archive_name}' '${archive_hash}'" <"${PREPARE_DIR}/receive_preparation.sh"
    secret="$(read_setting RPI_PASS)"
    remote_script="\"\${HOME}/audiofx/.work/${archive_hash}/raspbian/prepare_host.sh\""
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" \
        "sudo -S -p '' systemd-run --unit='audiofx-prepare-${archive_hash:0:12}' --collect --wait --pipe /bin/bash ${remote_script} '${SSH_TARGET%%@*}'" <<<"${secret}"
    unset secret
}

prepare_host
