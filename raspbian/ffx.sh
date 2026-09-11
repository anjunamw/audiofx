#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

RASPBIAN_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly RASPBIAN_ROOT
declare action="${1:-status}"
if [[ "${#}" -gt 0 ]]; then
    shift
fi
case "${action}" in
build)
    exec bash "${RASPBIAN_ROOT}/build.sh" "${@}"
    ;;
deploy)
    exec bash "${RASPBIAN_ROOT}/tools/deploy.sh" "${@}"
    ;;
check)
    exec bash "${RASPBIAN_ROOT}/tools/check.sh" "${@}"
    ;;
inspect | measure)
    exec bash "${RASPBIAN_ROOT}/tools/web_tool.sh" "${action}" "${@}"
    ;;
bootstrap)
    exec bash "${RASPBIAN_ROOT}/tools/bootstrap_key.sh" "${@}"
    ;;
status | probe | start | stop | restart | save | reload | load-profile | rate | reboot)
    exec bash "${RASPBIAN_ROOT}/tools/host.sh" "${action}" "${@}"
    ;;
help | --help | -h)
    printf 'Usage: ffx.sh [build|deploy|check|inspect|measure|bootstrap|status|probe|start|stop|restart|save|reload|load-profile|rate HZ|reboot]\n'
    printf 'Host settings: .local/hosts.env. Select a configured address with RPI_HOST_KEY.\n'
    ;;
*)
    printf 'Unknown command: %s\n' "${action}" >&2
    exit 1
    ;;
esac
