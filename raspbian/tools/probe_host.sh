#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

printf 'Kernel: '
uname -srm
if [[ -r /proc/device-tree/model ]]; then
    printf 'Board: '
    tr -d '\0' </proc/device-tree/model
    printf '\n'
fi
cat /etc/os-release
printf '\nCPU count: '
getconf _NPROCESSORS_ONLN
printf '\nMemory:\n'
free -h
printf '\nDisk:\n'
df -h .
printf '\nUSB device controllers:\n'
for controller in /sys/class/udc/*; do
    if [[ -e "${controller}" ]]; then
        printf '%s\n' "${controller##*/}"
    fi
done
printf '\nALSA cards:\n'
if [[ -r /proc/asound/cards ]]; then
    cat /proc/asound/cards
else
    printf 'No ALSA cards registered\n'
fi
if command -v aplay >/dev/null; then
    aplay -l
    arecord -l
fi
printf '\nInstalled audio packages:\n'
dpkg-query -W -f='${binary:Package} ${Version}\n' | awk '/^(shairport|alsa|pipewire|libasound|libsamplerate|librubberband)/'
printf '\nBuild tools:\n'
for build_tool in cargo rustc cc pkg-config; do
    if command -v "${build_tool}" >/dev/null; then
        "${build_tool}" --version
    else
        printf '%s is absent\n' "${build_tool}"
    fi
done
printf '\nSudo policy:\n'
if sudo -n -l; then
    printf 'Sudo policy listed successfully\n'
else
    printf 'Sudo policy requires authentication\n'
fi
