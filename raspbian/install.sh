#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

PACKAGE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PACKAGE_DIR
readonly INSTALL_DIR=/opt/audiofx
readonly DATA_DIR=/var/lib/audiofx
declare boot_config=''
declare airplay_changed=false

if [[ "$(id -u)" != 0 ]]; then
    printf 'Run this installer as root\n' >&2
    exit 1
fi
if [[ ! -x "${PACKAGE_DIR}/audiofx-pi" ]]; then
    printf 'The release package does not contain the audiofx-pi executable\n' >&2
    exit 1
fi
apt-get update
env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    alsa-utils libasound2-plugins shairport-sync avahi-daemon curl
if ! getent passwd audiofx >/dev/null; then
    useradd --system --user-group --home-dir "${DATA_DIR}" --create-home --groups audio --shell /usr/sbin/nologin audiofx
fi
install -d -m 755 "${INSTALL_DIR}" /etc/audiofx
install -d -m 750 -o audiofx -g audiofx "${DATA_DIR}"
install -m 755 "${PACKAGE_DIR}/audiofx-pi" "${INSTALL_DIR}/audiofx-pi.next"
mv "${INSTALL_DIR}/audiofx-pi.next" "${INSTALL_DIR}/audiofx-pi"
install -m 755 "${PACKAGE_DIR}/usb_gadget.sh" "${INSTALL_DIR}/usb_gadget.sh"
install -m 644 "${PACKAGE_DIR}/system/audiofx.service" /etc/systemd/system/audiofx.service
install -m 644 "${PACKAGE_DIR}/system/audiofx-usb.service" /etc/systemd/system/audiofx-usb.service
install -m 644 "${PACKAGE_DIR}/system/modules.conf" /etc/modules-load.d/audiofx.conf
install -m 644 "${PACKAGE_DIR}/system/modprobe.conf" /etc/modprobe.d/audiofx.conf
install -m 644 "${PACKAGE_DIR}/system/alsa.conf" /etc/audiofx/alsa.conf
if [[ ! -e /etc/default/audiofx ]]; then
    install -m 644 "${PACKAGE_DIR}/system/default.env" /etc/default/audiofx
fi
if [[ ! -e "${DATA_DIR}/config.toml" ]]; then
    install -m 640 -o audiofx -g audiofx "${PACKAGE_DIR}/config.toml" "${DATA_DIR}/config.toml"
fi
if [[ ! -e "${DATA_DIR}/routing.toml" ]]; then
    install -m 640 -o audiofx -g audiofx "${PACKAGE_DIR}/system/routing.toml" "${DATA_DIR}/routing.toml"
fi
if [[ -f /etc/asound.conf ]]; then
    cat /etc/asound.conf
    if ! grep -Fxq '</etc/audiofx/alsa.conf>' /etc/asound.conf; then
        cp -p /etc/asound.conf "${DATA_DIR}/asound-before-audiofx.conf"
        printf '\n</etc/audiofx/alsa.conf>\n' >>/etc/asound.conf
    fi
else
    printf '</etc/audiofx/alsa.conf>\n' >/etc/asound.conf
fi
if [[ -f /etc/shairport-sync.conf && ! -f "${DATA_DIR}/shairport-before-audiofx.conf" ]]; then
    cp -p /etc/shairport-sync.conf "${DATA_DIR}/shairport-before-audiofx.conf"
fi
if ! cmp -s "${PACKAGE_DIR}/system/shairport-sync.conf" /etc/shairport-sync.conf; then
    install -m 644 "${PACKAGE_DIR}/system/shairport-sync.conf" /etc/shairport-sync.conf
    airplay_changed=true
fi
modprobe snd-aloop
modprobe libcomposite
for candidate in /boot/firmware/config.txt /boot/config.txt; do
    if [[ -f "${candidate}" ]]; then
        boot_config="${candidate}"
        break
    fi
done
if [[ -n "${boot_config}" ]]; then
    cat "${boot_config}"
    if ! grep -Fxq 'dtoverlay=dwc2,dr_mode=peripheral' "${boot_config}"; then
        cp -p "${boot_config}" "${DATA_DIR}/boot-before-audiofx.txt"
        printf '\n[all]\ndtoverlay=dwc2,dr_mode=peripheral\n' >>"${boot_config}"
    fi
fi
declare has_controller=false
for candidate in /sys/class/udc/*; do
    if [[ -e "${candidate}" ]]; then
        has_controller=true
        break
    fi
done
if [[ "${has_controller}" == false ]]; then
    if command -v dtoverlay >/dev/null; then
        dtoverlay dwc2 dr_mode=peripheral
    fi
fi
systemctl daemon-reload
systemctl enable audiofx-usb.service audiofx.service avahi-daemon.service shairport-sync.service
systemctl start audiofx-usb.service
systemctl start avahi-daemon.service
if [[ "${airplay_changed}" == true ]]; then
    systemctl restart shairport-sync.service
else
    systemctl start shairport-sync.service
fi
systemctl restart audiofx.service
systemctl is-active audiofx.service shairport-sync.service avahi-daemon.service
cat /etc/default/audiofx
cat /etc/asound.conf
cat /etc/shairport-sync.conf
if [[ -n "${boot_config}" ]]; then
    cat "${boot_config}"
fi
printf 'AudioFX application, AirPlay receiver, and USB audio configuration installed\n'
