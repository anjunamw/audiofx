#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly ARCHIVE_NAME="${1}"
readonly ARCHIVE_HASH="${2}"
if [[ ! "${ARCHIVE_HASH}" =~ ^[a-f0-9]{64}$ || "${ARCHIVE_NAME}" != "audiofx-prepare-${ARCHIVE_HASH}.tar.gz" ]]; then
    printf 'Invalid preparation archive identity\n' >&2
    exit 1
fi
readonly ARCHIVE_PATH="${HOME}/${ARCHIVE_NAME}"
readonly RELEASE_DIR="${HOME}/audiofx/.work/${ARCHIVE_HASH}"
printf '%s  %s\n' "${ARCHIVE_HASH}" "${ARCHIVE_PATH}" | sha256sum --check
mkdir -p "${RELEASE_DIR}"
tar -xzf "${ARCHIVE_PATH}" -C "${RELEASE_DIR}"
printf 'Preparation source verified at %s\n' "${RELEASE_DIR}"
