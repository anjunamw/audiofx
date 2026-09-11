#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly AUTHORIZED_KEYS="${HOME}/.ssh/authorized_keys"
PUBLIC_KEY="$(printf '%s' "${1}" | base64 --decode)"
readonly PUBLIC_KEY
if [[ ! "${PUBLIC_KEY}" =~ ^ssh-ed25519[[:space:]][A-Za-z0-9+/=]+ ]]; then
    printf 'Invalid public key\n' >&2
    exit 1
fi
mkdir -p "${HOME}/.ssh"
if [[ ! -f "${AUTHORIZED_KEYS}" ]]; then
    touch "${AUTHORIZED_KEYS}"
fi
if ! grep -Fqx -- "${PUBLIC_KEY}" "${AUTHORIZED_KEYS}"; then
    printf '\n%s\n' "${PUBLIC_KEY}" >>"${AUTHORIZED_KEYS}"
fi
chmod 700 "${HOME}/.ssh"
chmod 600 "${AUTHORIZED_KEYS}"
grep -Fqx -- "${PUBLIC_KEY}" "${AUTHORIZED_KEYS}"
printf 'Authorized public key verified\n'
