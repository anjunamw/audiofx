#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

RASPBIAN_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly RASPBIAN_ROOT
PROJECT_ROOT="$(cd -- "${RASPBIAN_ROOT}/.." && pwd)"
readonly PROJECT_ROOT
readonly ARCHIVE="${PROJECT_ROOT}/dist/audiofx-pi-aarch64.tar.gz"
readonly AUDIT_DIR="${RASPBIAN_ROOT}/.work/reports/package-audit"
mkdir -p "${AUDIT_DIR}"
tar -tzf "${ARCHIVE}" >"${AUDIT_DIR}/members.txt"
declare member
while IFS= read -r member; do
    case "${member}" in
    ./ | ./audiofx-pi | ./config.toml | ./install.sh | ./usb_gadget.sh | ./system/ | ./system/default.env | ./system/alsa.conf | ./system/modprobe.conf | ./system/audiofx.service | ./system/routing.toml | ./system/modules.conf | ./system/audiofx-usb.service | ./system/shairport-sync.conf)
        ;;
    *)
        printf 'Unexpected release member: %s\n' "${member}" >&2
        exit 1
        ;;
    esac
done <"${AUDIT_DIR}/members.txt"
tar -xOf "${ARCHIVE}" ./audiofx-pi | strings >"${AUDIT_DIR}/binary-strings.txt"
if [[ ! -s "${AUDIT_DIR}/binary-strings.txt" ]]; then
    printf 'The release executable is empty or unreadable\n' >&2
    exit 1
fi
declare scan_status=0
grep -En '/(Users|home)/[^/]+/' "${AUDIT_DIR}/binary-strings.txt" || scan_status="${?}"
if [[ "${scan_status}" != 1 ]]; then
    printf 'Release path audit failed with status %s\n' "${scan_status}" >&2
    exit 1
fi
printf 'Release file inventory and embedded path audit passed\n'
