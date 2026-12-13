#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: bash tools/build.sh [all|prepare|sof|ko|app|package] [OPTIONS]

Default: all = prepare dependencies, compile SOF + HPS packaging, build KO,
build application, then create dist/llama2-agilex5-board.zip.
Run the complete flow in WSL with Windows Quartus 25.1.1 installed.
Linux also supports prepare, ko, app and package.

  --quartus-root DIR  Quartus directory (default: /mnt/c/altera_pro/25.1.1/quartus)
  --toolchain-bin DIR Existing compiler bin directory; skips default compiler download
  --kdir DIR          Existing kernel tree; skips default kernel download
  --cross-prefix TEXT Compiler prefix (default: aarch64-none-linux-gnu-)
  --deps-dir DIR      External dependency directory (default: ../llama2-agilex5-download-cache)
  --jobs COUNT        Kernel build parallelism (default: 4)
  --model FILE        FP32 stories15M.bin (default: models/stories15M.bin)
  --tokenizer FILE    tokenizer.bin (default: models/tokenizer.bin)
  --help             Show help

archive/config.gz is a versioned project input. The compiler and Linux kernel
archives are external dependencies; missing archives are downloaded with curl,
SHA256 checked and extracted under the dependency directory by default.
package requires receipts from successful sof, ko and app commands.
No board programming, SSH, service changes or Git operations are performed.
Environment: QUARTUS_ROOTDIR, TOOLCHAIN_BIN, CROSS_COMPILE, KDIR, LLAMA_DEPS_DIR,
BUILD_JOBS. Explicit command-line options override environment settings.
SOF/KO together require a Linux-hosted compiler inside WSL; app alone also
supports the Windows compiler through the existing build_sw.sh detection.
USAGE
}

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
target=all
if (($#)) && [[ "$1" != -* ]]; then target=$1; shift; fi
quartus_root=${QUARTUS_ROOTDIR:-/mnt/c/altera_pro/25.1.1/quartus}
toolchain_bin=${TOOLCHAIN_BIN:-}
kernel_directory=${KDIR:-}
cross_prefix=${CROSS_COMPILE-aarch64-none-linux-gnu-}
deps_dir=${LLAMA_DEPS_DIR:-$root/../llama2-agilex5-download-cache}
jobs=${BUILD_JOBS:-4}
model=$root/models/stories15M.bin
tokenizer=$root/models/tokenizer.bin
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --cross-prefix)
            (($# >= 2)) && [[ "$2" != --* ]] || { printf 'Missing value: %s\n' "$1" >&2; exit 2; }
            cross_prefix=$2
            shift 2 ;;
        --quartus-root|--toolchain-bin|--kdir|--deps-dir|--jobs|--model|--tokenizer)
            (($# >= 2)) && [[ -n "$2" && "$2" != --* ]] || { printf 'Missing value: %s\n' "$1" >&2; exit 2; }
            case "$1" in
                --quartus-root) quartus_root=$2 ;;
                --toolchain-bin) toolchain_bin=$2 ;;
                --kdir) kernel_directory=$2 ;;
                --deps-dir) deps_dir=$2 ;;
                --jobs) jobs=$2 ;;
                --model) model=$2 ;;
                --tokenizer) tokenizer=$2 ;;
            esac
            shift 2 ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; exit 2 ;;
    esac
done
case "$target" in all|prepare|sof|ko|app|package) ;; *) usage >&2; exit 2 ;; esac
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'Jobs must be positive.\n' >&2; exit 2; }
[[ $(uname -s) == Linux* ]] || { printf 'Run this entry in WSL (or Linux for software-only targets).\n' >&2; exit 2; }
command -v python3 >/dev/null
command -v flock >/dev/null
mkdir -p -- "$root/.build"
exec 9>"$root/.build/flow.lock"
flock -n 9 || { printf 'Another unified build owns this project.\n' >&2; exit 1; }
# Resolve paths before changing directory so relative CLI paths stay meaningful.
resolve_path() {
    local supplied=$1
    if [[ "$supplied" =~ ^[A-Za-z]:[/\\] ]]; then
        command -v wslpath >/dev/null || { printf 'Use a Linux path on this host: %s\n' "$supplied" >&2; return 2; }
        supplied=$(wslpath -u "$supplied")
    fi
    python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$supplied"
}
deps_dir=$(resolve_path "$deps_dir")
model=$(resolve_path "$model")
tokenizer=$(resolve_path "$tokenizer")
quartus_root=$(resolve_path "$quartus_root")
if [[ -n "$toolchain_bin" ]]; then toolchain_bin=$(resolve_path "$toolchain_bin"); fi
if [[ -n "$kernel_directory" ]]; then kernel_directory=$(resolve_path "$kernel_directory"); fi
if [[ -n "$kernel_directory" && ( "$target" == all || "$target" == prepare || "$target" == ko ) ]]; then
    [[ -s "$kernel_directory/Makefile" ]] || {
        printf 'Configured kernel tree has no Makefile: %s\nUnset KDIR or omit --kdir to automatically prepare kernel sources in the external dependency directory.\n' "$kernel_directory" >&2
        exit 2
    }
fi
if [[ -n "$toolchain_bin" && ( "$target" == all || "$target" == prepare || "$target" == ko || "$target" == app ) ]]; then
    [[ -d "$toolchain_bin" ]] || {
        printf 'Configured compiler bin directory does not exist: %s\nUnset TOOLCHAIN_BIN or omit --toolchain-bin to automatically prepare the compiler in the external dependency directory.\n' "$toolchain_bin" >&2
        exit 2
    }
fi
cd -- "$root"
compiler=${toolchain_bin:-$deps_dir/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/bin}
kernel=${kernel_directory:-$deps_dir/linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9}

prepare() {
    local component=$1
    if [[ -n "$toolchain_bin" ]]; then
        case "$component" in
            all) component=kernel ;;
            toolchain) return 0 ;;
        esac
    fi
    if [[ -n "$kernel_directory" ]]; then
        case "$component" in
            all) component=toolchain ;;
            kernel) return 0 ;;
        esac
    fi
    python3 -B tools/prepare_deps.py --cache-dir "$deps_dir" --component "$component"
}
identity_check() { python3 -B tools/update_gemv_build_id.py --check; }
build_sof() {
    rm -f -- .build/sof.json
    bash tools/build_main.sh --quartus-root "$quartus_root"
    bash tools/build_main.sh --package-hps --quartus-root "$quartus_root"
    python3 -B tools/package_board.py --stamp sof
}
build_ko() {
    rm -f -- .build/ko.json
    identity_check
    bash tools/build_sw.sh module --toolchain-bin "$compiler" --cross-prefix "$cross_prefix" \
        --kdir "$kernel" --kernel-config "$root/archive/config.gz" \
        --kernel-release 6.12.11-g0fd834169474 --jobs "$jobs"
    python3 -B tools/package_board.py --stamp ko
}
build_app() {
    rm -f -- .build/app.json
    identity_check
    bash tools/build_sw.sh app --toolchain-bin "$compiler" --cross-prefix "$cross_prefix"
    python3 -B tools/package_board.py --stamp app
}
package() {
    identity_check
    python3 -B tools/package_board.py --model "$model" --tokenizer "$tokenizer"
}
case "$target" in
    all)
        [[ -s "$model" && -s "$tokenizer" ]] || { printf 'Missing model/tokenizer; see README.md before building.\n' >&2; exit 1; }
        prepare all
        build_sof
        build_ko
        build_app
        package ;;
    prepare) prepare all ;;
    sof) build_sof ;;
    ko) prepare all; build_ko ;;
    app) prepare toolchain; build_app ;;
    package) package ;;
esac
