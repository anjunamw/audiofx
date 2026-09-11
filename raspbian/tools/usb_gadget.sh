#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

readonly GADGET_ROOT=/sys/kernel/config/usb_gadget/audiofx
if [[ -r /proc/device-tree/model ]]; then
    case "$(tr -d '\0' </proc/device-tree/model)" in
    "Raspberry Pi 3 Model B"*)
        printf 'This Raspberry Pi exposes USB host ports only; USB audio device mode is unavailable\n' >&2
        exit 1
        ;;
    esac
fi
declare controller='' serial=''
for candidate in /sys/class/udc/*; do
    if [[ -e "${candidate}" ]]; then
        controller="${candidate##*/}"
        break
    fi
done
if [[ -z "${controller}" ]]; then
    printf 'No USB device controller is available; enable the dwc2 peripheral overlay\n' >&2
    exit 1
fi
modprobe libcomposite
if ! mountpoint -q /sys/kernel/config; then
    mount -t configfs none /sys/kernel/config
fi
if [[ -f "${GADGET_ROOT}/UDC" && -n "$(<"${GADGET_ROOT}/UDC")" ]]; then
    printf 'AudioFX USB audio is already bound\n'
    exit 0
fi
mkdir -p "${GADGET_ROOT}"
printf '0x1d6b' >"${GADGET_ROOT}/idVendor"
printf '0x0104' >"${GADGET_ROOT}/idProduct"
printf '0x0200' >"${GADGET_ROOT}/bcdUSB"
printf '0x0100' >"${GADGET_ROOT}/bcdDevice"
mkdir -p "${GADGET_ROOT}/strings/0x409"
serial="$(tr -d '\0' </proc/device-tree/serial-number)"
printf '%s' "${serial}" >"${GADGET_ROOT}/strings/0x409/serialnumber"
printf 'AudioFX' >"${GADGET_ROOT}/strings/0x409/manufacturer"
printf 'AudioFX DSP' >"${GADGET_ROOT}/strings/0x409/product"
mkdir -p "${GADGET_ROOT}/configs/c.1/strings/0x409"
printf 'Stereo playback and processed capture' >"${GADGET_ROOT}/configs/c.1/strings/0x409/configuration"
printf '0xC0' >"${GADGET_ROOT}/configs/c.1/bmAttributes"
printf '250' >"${GADGET_ROOT}/configs/c.1/MaxPower"
mkdir -p "${GADGET_ROOT}/functions/uac2.usb0"
for direction in c p; do
    printf '3' >"${GADGET_ROOT}/functions/uac2.usb0/${direction}_chmask"
    printf '44100,48000,96000,192000,384000' >"${GADGET_ROOT}/functions/uac2.usb0/${direction}_srate"
    printf '4' >"${GADGET_ROOT}/functions/uac2.usb0/${direction}_ssize"
done
if [[ ! -L "${GADGET_ROOT}/configs/c.1/uac2.usb0" ]]; then
    ln -s "${GADGET_ROOT}/functions/uac2.usb0" "${GADGET_ROOT}/configs/c.1/uac2.usb0"
fi
printf '%s' "${controller}" >"${GADGET_ROOT}/UDC"
[[ "$(<"${GADGET_ROOT}/UDC")" == "${controller}" ]]
printf 'AudioFX USB playback and capture are bound to %s\n' "${controller}"
cat /proc/asound/cards
