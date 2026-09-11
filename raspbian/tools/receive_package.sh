#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly ARCHIVE_NAME="${1}"
readonly ARCHIVE_HASH="${2}"
if [[ "$(uname -m)" != aarch64 ]]; then
    printf 'The ARM64 package requires a 64-bit aarch64 operating system\n' >&2
    exit 1
fi
if [[ ! "${ARCHIVE_HASH}" =~ ^[a-f0-9]{64}$ || "${ARCHIVE_NAME}" != "audiofx-package-${ARCHIVE_HASH}.tar.gz" ]]; then
    printf 'Invalid package identity\n' >&2
    exit 1
fi
readonly ARCHIVE_PATH="${HOME}/${ARCHIVE_NAME}"
readonly RELEASE_DIR="${HOME}/audiofx/.work/package-${ARCHIVE_HASH}"
printf '%s  %s\n' "${ARCHIVE_HASH}" "${ARCHIVE_PATH}" | sha256sum --check
mkdir -p "${RELEASE_DIR}"
tar -xzf "${ARCHIVE_PATH}" -C "${RELEASE_DIR}"
"${RELEASE_DIR}/audiofx-pi" --help
printf 'Release executable runs on %s\n' "$(uname -m)"
