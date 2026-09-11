#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

RASPBIAN_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly RASPBIAN_ROOT
PROJECT_ROOT="$(cd -- "${RASPBIAN_ROOT}/.." && pwd)"
readonly PROJECT_ROOT
export PROJECT_ROOT
readonly ENV_FILE="${RASPBIAN_ROOT}/.local/hosts.env"
readonly STATE_DIR="${RASPBIAN_ROOT}/.work/ssh"
readonly IDENTITY_FILE="${HOME}/.ssh/id_ed25519"
declare -a SSH_OPTIONS=()
declare -a HASH_COMMAND=()
declare SSH_TARGET=''

fail() {
    printf '%s\n' "${1}" >&2
    exit 1
}

read_setting() {
    local wanted="${1}" key value
    if [[ "${wanted}" == RPI_IP ]]; then
        wanted="${RPI_HOST_KEY:-RPI_IP}"
    fi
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
    fail "Missing ${wanted} in .local/hosts.env"
}

initialize_connection() {
    local rpi_host rpi_user dependency endpoint_hash
    for dependency in ssh mkdir cut; do
        if ! command -v "${dependency}" >/dev/null; then
            fail "Required command is absent: ${dependency}"
        fi
    done
    [[ -r "${ENV_FILE}" ]] || fail 'Configure .local/hosts.env with the target host credentials'
    [[ -r "${IDENTITY_FILE}" ]] || fail 'The configured SSH identity is absent or unreadable'
    if command -v sha256sum >/dev/null; then
        HASH_COMMAND=(sha256sum)
    elif command -v shasum >/dev/null; then
        HASH_COMMAND=(shasum -a 256)
    else
        fail 'A SHA-256 utility is required: sha256sum or shasum'
    fi
    rpi_host="$(read_setting RPI_IP)"
    rpi_user="$(read_setting RPI_USER)"
    [[ "${rpi_host}" =~ ^[a-zA-Z0-9][a-zA-Z0-9.:-]*$ ]] || fail 'Invalid RPI_IP'
    [[ "${rpi_user}" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || fail 'Invalid RPI_USER'
    endpoint_hash="$(printf '%s' "${rpi_user}@${rpi_host}" | "${HASH_COMMAND[@]}" | cut -c 1-12)"
    mkdir -p "${STATE_DIR}"
    SSH_OPTIONS=(-i "${IDENTITY_FILE}" -o BatchMode=yes -o IdentitiesOnly=yes
        -o ConnectTimeout=10 -o ConnectionAttempts=1
        -o ControlMaster=auto -o ControlPersist=15m
        -o "ControlPath=${STATE_DIR}/${endpoint_hash}"
        -o ServerAliveInterval=30 -o ServerAliveCountMax=3)
    SSH_TARGET="${rpi_user}@${rpi_host}"
}

hash_file() {
    local digest
    digest="$("${HASH_COMMAND[@]}" "${1}")"
    printf '%s' "${digest:0:64}"
}

run_privileged() {
    local secret
    secret="$(read_setting RPI_PASS)"
    ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" "sudo -S -p '' ${1}" <<<"${secret}"
    unset secret
}
