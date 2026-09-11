#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

BUILD_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly BUILD_SCRIPT_DIR
if [[ ! -r "${BUILD_SCRIPT_DIR}/tools/connection.sh" ]]; then
    printf 'Deployment connection library is absent\n' >&2
    exit 1
fi
source "${BUILD_SCRIPT_DIR}/tools/connection.sh"
export RPI_HOST_KEY="${RPI_HOST_KEY:-RPI_BUILD_IP}"
initialize_connection
bash "${RASPBIAN_ROOT}/tools/check.sh"
declare archive archive_hash archive_name remote_script
mkdir -p "${RASPBIAN_ROOT}/.work/packages" "${PROJECT_ROOT}/dist"
archive="${RASPBIAN_ROOT}/.work/packages/source.tar.gz"
COPYFILE_DISABLE=1 tar --format=ustar -czf "${archive}" -C "${PROJECT_ROOT}" \
    config.toml raspbian/Cargo.toml raspbian/Cargo.lock raspbian/Sources/audiofx raspbian/Tests \
    raspbian/Sources/web/index.html raspbian/Sources/web/style.css raspbian/.work/web/app.js \
    raspbian/tools/system raspbian/tools/build_remote.sh raspbian/tools/install.sh raspbian/tools/usb_gadget.sh
archive_hash="$(hash_file "${archive}")"
archive_name="audiofx-prepare-${archive_hash}.tar.gz"
scp "${SSH_OPTIONS[@]}" "${archive}" "${SSH_TARGET}:${archive_name}"
ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" "bash -s -- '${archive_name}' '${archive_hash}'" <"${RASPBIAN_ROOT}/tools/receive_source.sh"
remote_script="\"\${HOME}/audiofx/.work/${archive_hash}/raspbian/tools/build_remote.sh\""
run_privileged "systemd-run --unit='audiofx-build-${archive_hash:0:12}' --collect --wait --pipe /bin/bash ${remote_script} '${SSH_TARGET%%@*}'"
scp "${SSH_OPTIONS[@]}" "${SSH_TARGET}:audiofx/.work/${archive_hash}/raspbian/audiofx-pi-aarch64.tar.gz" "${PROJECT_ROOT}/dist/audiofx-pi-aarch64.tar.gz"
bash "${RASPBIAN_ROOT}/tools/audit_package.sh"
printf 'Built dist/audiofx-pi-aarch64.tar.gz (%s)\n' "$(hash_file "${PROJECT_ROOT}/dist/audiofx-pi-aarch64.tar.gz")"
