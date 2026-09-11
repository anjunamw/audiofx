#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly ENV_FILE="${SCRIPT_DIR}/.env"
readonly STATE_DIR="${SCRIPT_DIR}/.work/ssh"
readonly IDENTITY_FILE="${HOME}/.ssh/id_ed25519"
declare -a SSH_OPTIONS=()
declare SSH_TARGET=''

fail() {
    printf '%s\n' "${1}" >&2
    exit 1
}

read_setting() {
    local wanted="${1}" key value
    while IFS='=' read -r key value || [[ -n "${key}" ]]; do
        key="${key//[[:space:]]/}"
        if [[ "${key}" == "${wanted}" ]]; then
            value="${value%$'\r'}"
            value="${value#"${value%%[![:space:]]*}"}"
            value="${value%"${value##*[![:space:]]}"}"
            if [[ "${value}" == \"*\" || "${value}" == \'*\' ]]; then
                value="${value:1:${#value}-2}"
            fi
            printf '%s' "${value}"
            return 0
        fi
    done <"${ENV_FILE}"
    fail "Missing ${wanted} in raspbian/.env"
}

initialize_connection() {
    local rpi_host rpi_user dependency endpoint_hash
    for dependency in ssh mkdir shasum cut; do
        if ! command -v "${dependency}" >/dev/null; then
            fail "Required command is absent: ${dependency}"
        fi
    done
    [[ -r "${ENV_FILE}" ]] || fail 'raspbian/.env is absent or unreadable'
    [[ -r "${IDENTITY_FILE}" ]] || fail 'The configured SSH identity is absent or unreadable'
    rpi_host="$(read_setting RPI_IP)"
    rpi_user="$(read_setting RPI_USER)"
    [[ "${rpi_host}" =~ ^[a-zA-Z0-9][a-zA-Z0-9.:-]*$ ]] || fail 'Invalid RPI_IP'
    [[ "${rpi_user}" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || fail 'Invalid RPI_USER'
    endpoint_hash="$(printf '%s' "${rpi_user}@${rpi_host}" | shasum -a 256 | cut -c 1-12)"
    mkdir -p "${STATE_DIR}"
    SSH_OPTIONS=(-i "${IDENTITY_FILE}" -o BatchMode=yes -o IdentitiesOnly=yes
        -o ConnectTimeout=10 -o ConnectionAttempts=1
        -o ControlMaster=auto -o ControlPersist=15m
        -o "ControlPath=${STATE_DIR}/${endpoint_hash}"
        -o ServerAliveInterval=30 -o ServerAliveCountMax=3)
    SSH_TARGET="${rpi_user}@${rpi_host}"
}

main() {
    initialize_connection
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" 'bash -s' <"${SCRIPT_DIR}/host_probe.sh"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "${@}"
fi
