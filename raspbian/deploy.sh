#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

DEPLOY_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly DEPLOY_DIR
if [[ ! -r "${DEPLOY_DIR}/inspect.sh" ]]; then
    printf 'inspect.sh is absent or unreadable\n' >&2
    exit 1
fi
source "${DEPLOY_DIR}/inspect.sh"

deploy() {
    local repository archive archive_hash archive_name secret remote_script rpi_host
    bash "${DEPLOY_DIR}/build.sh"
    initialize_connection
    repository="$(cd -- "${DEPLOY_DIR}/.." && pwd)"
    archive="${DEPLOY_DIR}/.work/deployment.tar.gz"
    COPYFILE_DISABLE=1 tar --format=ustar -czf "${archive}" -C "${repository}" \
        config.toml raspbian/Cargo.toml raspbian/Cargo.lock raspbian/src \
        raspbian/web/index.html raspbian/web/style.css raspbian/web/app.js \
        raspbian/system raspbian/remote_build.sh raspbian/install.sh raspbian/usb_gadget.sh
    archive_hash="$(shasum -a 256 "${archive}" | cut -c 1-64)"
    archive_name="audiofx-prepare-${archive_hash}.tar.gz"
    scp "${SSH_OPTIONS[@]}" "${archive}" "${SSH_TARGET}:${archive_name}"
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" "bash -s -- '${archive_name}' '${archive_hash}'" <"${DEPLOY_DIR}/receive_preparation.sh"
    secret="$(read_setting RPI_PASS)"
    remote_script="\"\${HOME}/audiofx/.work/${archive_hash}/raspbian/remote_build.sh\""
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" \
        "sudo -S -p '' systemd-run --unit='audiofx-deploy-${archive_hash:0:12}' --collect --wait --pipe /bin/bash ${remote_script} '${SSH_TARGET%%@*}'" <<<"${secret}"
    unset secret
    scp "${SSH_OPTIONS[@]}" "${SSH_TARGET}:audiofx/.work/${archive_hash}/raspbian/audiofx-pi-aarch64.tar.gz" "${DEPLOY_DIR}/audiofx-pi-aarch64.tar.gz"
    rpi_host="$(read_setting RPI_IP)"
    curl --fail --silent --show-error "http://${rpi_host}:8080/api/state"
    printf '\nAudioFX deployed at http://%s:8080/\n' "${rpi_host}"
    shasum -a 256 "${DEPLOY_DIR}/audiofx-pi-aarch64.tar.gz"
}

deploy
