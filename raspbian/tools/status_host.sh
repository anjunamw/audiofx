#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

systemctl show audiofx.service audiofx-usb.service shairport-sync.service \
    -p Id -p ActiveState -p SubState -p Result -p ConditionResult -p ExecMainStatus \
    -p MemoryCurrent -p CPUUsageNSec -p TasksCurrent
printf '\nAudio devices:\n'
cat /proc/asound/cards
cat /proc/asound/pcm
printf '\nHDMI audio sinks:\n'
for sink in /proc/asound/card*/eld*; do
    if [[ -r "${sink}" ]]; then
        printf '%s\n' "${sink}"
        cat "${sink}"
    fi
done
printf '\nHDMI connector state:\n'
for connector in /sys/class/drm/card*-HDMI-A-*/status; do
    if [[ -r "${connector}" ]]; then
        printf '%s: ' "${connector}"
        cat "${connector}"
    fi
done
printf '\nUSB controllers:\n'
for controller in /sys/class/udc/*; do
    if [[ -e "${controller}" ]]; then
        printf '%s\n' "${controller##*/}"
        for attribute in state current_speed maximum_speed; do
            if [[ -r "${controller}/${attribute}" ]]; then
                printf '%s: ' "${attribute}"
                cat "${controller}/${attribute}"
            fi
        done
    fi
done
printf '\nALSA device names:\n'
aplay -L
printf '\nAudio process CPU and resident memory (KiB):\n'
ps -C audiofx-pi,shairport-sync,arecord,aplay -o pid,ppid,comm,pcpu,rss
printf '\nCurrent service messages:\n'
declare service invocation
for service in audiofx.service audiofx-usb.service shairport-sync.service; do
    invocation="$(systemctl show "${service}" -p InvocationID --value)"
    journalctl "_SYSTEMD_INVOCATION_ID=${invocation}" --no-pager
done
