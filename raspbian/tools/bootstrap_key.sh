#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

BOOTSTRAP_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly BOOTSTRAP_DIR
if [[ ! -r "${BOOTSTRAP_DIR}/connection.sh" ]]; then
    printf 'Deployment connection library is absent\n' >&2
    exit 1
fi
source "${BOOTSTRAP_DIR}/connection.sh"

bootstrap() {
    local rpi_host rpi_user public_key encoded_key secret
    [[ -r "${ENV_FILE}" ]] || fail 'Configure .local/hosts.env with the target host credentials'
    [[ -r "${IDENTITY_FILE}.pub" ]] || fail 'The configured SSH public key is absent'
    if ! command -v sshpass >/dev/null; then
        fail 'sshpass is required for this one-time key installation'
    fi
    rpi_host="$(read_setting RPI_IP)"
    rpi_user="$(read_setting RPI_USER)"
    [[ "${rpi_host}" =~ ^[a-zA-Z0-9][a-zA-Z0-9.:-]*$ ]] || fail 'Invalid RPI_IP'
    [[ "${rpi_user}" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || fail 'Invalid RPI_USER'
    public_key="$(<"${IDENTITY_FILE}.pub")"
    encoded_key="$(printf '%s' "${public_key}" | base64 | tr -d '\n')"
    secret="$(read_setting RPI_PASS)"
    sshpass -d 3 ssh -T \
        -o BatchMode=no \
        -o PreferredAuthentications=password -o PubkeyAuthentication=no \
        -o NumberOfPasswordPrompts=1 -o ConnectTimeout=10 \
        "${rpi_user}@${rpi_host}" "bash -s -- '${encoded_key}'" \
        3<<<"${secret}" <"${BOOTSTRAP_DIR}/install_key.sh"
    unset secret
    printf 'Public key installed; verifying key authentication and host capabilities\n'
    initialize_connection
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" 'bash -s' <"${BOOTSTRAP_DIR}/probe_host.sh"
}

bootstrap
