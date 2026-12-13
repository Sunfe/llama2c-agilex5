#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: bash tools/build_main.sh [--package-hps] [--quartus-root PATH] [--python PATH]

Default: update/check BUILD_ID, generate Qsys and PLL, compile golden_top,
and check BUILD_ID again. Requires WSL or MSYS2 and Windows Quartus.
--package-hps: check BUILD_ID and package an existing SOF with the SPL hex.
Review fitter, timing and physical checks before using --package-hps.
Paths must use the current shell's syntax (/mnt/c/... or /c/...).
QUARTUS_ROOTDIR and PYTHON can also override the default executable paths.
No PowerShell is invoked. This script does not program the board.
USAGE
}

mode=build
quartus_root=${QUARTUS_ROOTDIR:-}
python_command=${PYTHON:-}
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --package-hps) mode=package; shift ;;
        --quartus-root|--python)
            if (($# < 2)) || [[ -z "$2" || "$2" == --* ]]; then
                printf 'Missing value for %s\n' "$1" >&2
                exit 2
            fi
            if [[ "$1" == --quartus-root ]]; then quartus_root=$2; else python_command=$2; fi
            shift 2
            ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

case "$(uname -s)" in
    MSYS*|MINGW*)
        windows_drive=/c
        path_converter=cygpath
        python_command=${python_command:-/c/Python315/python.exe}
        ;;
    Linux*)
        if ! command -v wslpath >/dev/null 2>&1; then
            printf 'This script requires WSL or MSYS2 with Windows Quartus.\n' >&2
            exit 2
        fi
        windows_drive=/mnt/c
        path_converter=wslpath
        python_command=${python_command:-python3}
        ;;
    *) printf 'This script requires WSL or MSYS2.\n' >&2; exit 2 ;;
esac
quartus_root=${quartus_root:-$windows_drive/altera_pro/25.1.1/quartus}
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
hardware_root=$project_root/hw/ghrd
lock_directory=$project_root.quartus_build_owner.d
tasklist=$(command -v tasklist.exe || printf '%s/Windows/System32/tasklist.exe' "$windows_drive")
qsys_generate=$quartus_root/sopc_builder/bin/qsys-generate.exe
quartus_shell=$quartus_root/bin64/quartus_sh.exe
quartus_pfg=$quartus_root/bin64/quartus_pfg.exe

command -v "$path_converter" >/dev/null
command -v "$python_command" >/dev/null
required_tools=("$tasklist")
if [[ "$mode" == build ]]; then
    required_tools+=("$qsys_generate" "$quartus_shell")
else
    required_tools+=("$quartus_pfg")
fi
for executable in "${required_tools[@]}"; do
    if [[ ! -f "$executable" ]]; then
        printf 'Required Windows tool missing: %s\n' "$executable" >&2
        exit 2
    fi
done
windows_hardware=$("$path_converter" -w "$hardware_root")
windows_hardware=${windows_hardware//\\//}
if [[ ! "$windows_hardware" =~ ^[A-Za-z]:/ ]]; then
    printf 'Keep the FPGA checkout on a Windows drive accessible to Quartus.\n' >&2
    exit 2
fi

if ! mkdir -- "$lock_directory"; then
    printf 'Build lock busy: %s\n' "$lock_directory" >&2
    exit 1
fi
cleanup() {
    rmdir -- "$lock_directory" || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

process_list=$(MSYS2_ARG_CONV_EXCL='*' "$tasklist" /FO CSV /NH)
if printf '%s\n' "$process_list" | grep -Ei '^"(quartus[^"]*|qsys[^"]*|ip-generate[^"]*|ip-deploy[^"]*|javaw?)\.exe"'; then
    printf 'Close existing Quartus/Qsys and Java processes before building or packaging.\n' >&2
    exit 1
fi

cd -- "$project_root"
if [[ "$mode" == build ]]; then
    "$python_command" -B tools/update_gemv_build_id.py
fi
"$python_command" -B tools/update_gemv_build_id.py --check
cd -- "$hardware_root"

if [[ "$mode" == package ]]; then
    for input in output_files/golden_top.sof software/u-boot/spl/u-boot-spl-dtb.hex; do
        if [[ ! -s "$input" ]]; then
            printf 'Required packaging input missing or empty: %s\n' "$input" >&2
            exit 1
        fi
    done
    MSYS2_ARG_CONV_EXCL='*' "$quartus_pfg" -c output_files/golden_top.sof \
        output_files/golden_top_hps.sof -o hps_path=software/u-boot/spl/u-boot-spl-dtb.hex
    printf 'HPS SOF: %s/output_files/golden_top_hps.sof\n' "$hardware_root"
else
    search_paths="$windows_hardware/custom_ip/**/*"
    for directory in gemv_var_fp32 cls_bw_probe gemv_4x4_test fp32_board_test ddr_test_master; do
        search_paths+=",$windows_hardware/ip/$directory"
    done
    search_paths+=',$'
    MSYS2_ARG_CONV_EXCL='*' "$qsys_generate" qsys_top.qsys --synthesis=VERILOG \
        --quartus-project=golden_top "--search-path=$search_paths"
    MSYS2_ARG_CONV_EXCL='*' "$qsys_generate" ip/pll.ip --synthesis=VERILOG --quartus-project=golden_top
    "$python_command" -B ../../tools/update_gemv_build_id.py --check
    MSYS2_ARG_CONV_EXCL='*' "$quartus_shell" --flow compile golden_top
    "$python_command" -B ../../tools/update_gemv_build_id.py --check
    printf 'Raw SOF: %s/output_files/golden_top.sof\n' "$hardware_root"
    printf 'Review fitter, timing and physical checks before running --package-hps.\n'
fi
