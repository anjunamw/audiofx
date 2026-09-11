#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

PACKAGE_DEPLOY_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PACKAGE_DEPLOY_DIR
if [[ ! -r "${PACKAGE_DEPLOY_DIR}/connection.sh" ]]; then
    printf 'Deployment connection library is absent\n' >&2
    exit 1
fi
source "${PACKAGE_DEPLOY_DIR}/connection.sh"

deploy_package() {
    local archive archive_hash archive_name remote_script rpi_host
    archive="${PROJECT_ROOT}/dist/audiofx-pi-aarch64.tar.gz"
    [[ -r "${archive}" ]] || fail 'Build the ARM64 release package before deployment'
    initialize_connection
    archive_hash="$(hash_file "${archive}")"
    archive_name="audiofx-package-${archive_hash}.tar.gz"
    scp "${SSH_OPTIONS[@]}" "${archive}" "${SSH_TARGET}:${archive_name}"
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" "bash -s -- '${archive_name}' '${archive_hash}'" <"${PACKAGE_DEPLOY_DIR}/receive_package.sh"
    remote_script="\"\${HOME}/audiofx/.work/package-${archive_hash}/install.sh\""
    run_privileged "systemd-run --unit='audiofx-install-${archive_hash:0:12}' --collect --wait --pipe /bin/bash ${remote_script}"
    rpi_host="$(read_setting RPI_IP)"
    mkdir -p "${RASPBIAN_ROOT}/.work/reports"
    curl --fail --silent --show-error "http://${rpi_host}:8080/api/config" -o "${RASPBIAN_ROOT}/.work/reports/installed-config.json"
    jq '{routing, effective_sample_rate, sample_rate_limit}' "${RASPBIAN_ROOT}/.work/reports/installed-config.json"
    printf 'Package %s deployed at http://%s:8080/\n' "${archive_hash}" "${rpi_host}"
}

deploy_package
