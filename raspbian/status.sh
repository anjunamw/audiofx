#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

STATUS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly STATUS_DIR
if [[ ! -r "${STATUS_DIR}/inspect.sh" ]]; then
    printf 'inspect.sh is absent or unreadable\n' >&2
    exit 1
fi
source "${STATUS_DIR}/inspect.sh"
initialize_connection
ssh -T "${SSH_OPTIONS[@]}" "${SSH_TARGET}" 'bash -s' <"${STATUS_DIR}/runtime_status.sh"
declare rpi_host
rpi_host="$(read_setting RPI_IP)"
curl --fail --silent --show-error "http://${rpi_host}:8080/api/state" -o "${STATUS_DIR}/.work/runtime-state.json"
jq '{running, error, monitoring_only, sample_rate: .snapshot.sample_rate, input: .snapshot.input, output: .snapshot.output, processing_load: .snapshot.processing_load, output_clips: .snapshot.output_clips, frames_processed: .snapshot.frames_processed, stages: (.snapshot.stages | length)}' "${STATUS_DIR}/.work/runtime-state.json"
