#!/usr/bin/env bash
set -euo pipefail

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
module_path="$project_root/sw/kernel/cls_classifier64.ko"
application="$project_root/sw/run_fpga"

if [[ $# -lt 1 ]]; then
    printf 'Usage: sudo bash tools/run_board.sh model.bin [-z tokenizer.bin] [-i prompt] [-n positions] [-t temperature] [-p top_p] [-s seed]\n' >&2
    exit 2
fi
[[ $(id -u) -eq 0 ]] || { printf 'Run this helper with sudo.\n' >&2; exit 1; }
[[ $(uname -m) == aarch64 ]] || { printf 'An AArch64 board is required.\n' >&2; exit 1; }
[[ $(getconf PAGESIZE) -eq 4096 ]] || { printf 'The driver requires 4 KiB pages.\n' >&2; exit 1; }
[[ -x "$application" && -f "$module_path" && -f "$1" && -c /dev/mem ]] || {
    printf 'Missing application, matching kernel module, model or /dev/mem. Build and prepare the board first.\n' >&2
    exit 1
}
awk '{for (field=1; field<=NF; field++) if ($field ~ /^mem=/) {count++; if ($field != "mem=896M") invalid=1}} END {exit !(count==1 && !invalid)}' /proc/cmdline || {
    printf 'Boot Linux with exactly one mem=896M argument.\n' >&2
    exit 1
}
tr '\0' '\n' < /sys/firmware/devicetree/base/compatible | grep -qx 'intel,socfpga-agilex5' || {
    printf 'The device tree must identify intel,socfpga-agilex5.\n' >&2
    exit 1
}
available_kib=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
[[ ${available_kib:-0} -gt 524288 ]] || {
    printf 'More than 512 MiB MemAvailable is required; current MemAvailable is %s KiB.\n' "${available_kib:-0}" >&2
    exit 1
}
module_release=$(modinfo -F vermagic "$module_path")
[[ ${module_release%% *} == "$(uname -r)" ]] || { printf 'Kernel module vermagic does not match the running kernel.\n' >&2; exit 1; }
module_name=$(modinfo -F name "$module_path")
[[ $module_name == cls_classifier64 ]] || {
    printf 'Kernel module name is %s; rebuild cls_classifier64.ko from the updated sources and BUILD_ID. Renaming an old .ko is insufficient.\n' "$module_name" >&2
    exit 1
}

exec 9>/run/p1_01_board_owner.lock
flock -n 9 || { printf 'The board is owned by another process.\n' >&2; exit 1; }
exec 8>/run/de25_shared_ddr.lock
flock -n 8 || { printf 'Shared DDR is owned by another process.\n' >&2; exit 1; }
if [[ -e /dev/cls_classifier64 || -e /dev/cls1_classifier64 ]] || grep -Eq '^(cls_classifier64|cls1_classifier64) ' /proc/modules; then
    printf 'An existing classifier module is loaded. Confirm its owner and state before continuing.\n' >&2
    exit 1
fi
insmod "$module_path"
flock -u 8
if env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin "$application" "$@"; then
    flock -n 8
    rmmod cls_classifier64
else
    application_status=$?
    printf 'Inference failed (exit %s). The module is retained; do not force-unload it or start another request. Preserve stderr/dmesg and recover the board as described in README.md.\n' "$application_status" >&2
    exit "$application_status"
fi
