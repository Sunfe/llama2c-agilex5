#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: bash tools/build_sw.sh [app|module] [OPTIONS]

  --toolchain-bin DIR    Compiler bin directory; overrides archive discovery
  --cross-prefix PREFIX Tool prefix, including the trailing hyphen
  --kdir DIR            Target kernel tree; defaults under archive/ (module)
  --kernel-config FILE  Initial kernel config (.gz or plain); existing .config wins
  --kernel-release TEXT Expected target kernel release (module)
  --jobs COUNT          Parallel jobs for initial kernel build (default: 4)
  --check               Validate tools and paths without building
  --help                Show this help

Default target: app. Linux/WSL first use the GCC 11.2 toolchain under archive/,
then detect aarch64-none-linux-gnu- or aarch64-linux-gnu- on PATH.
TOOLCHAIN_BIN, CROSS_COMPILE, LLAMA_DEPS_DIR, KDIR, MAKE,
KERNEL_CONFIG, KERNEL_RELEASE and BUILD_JOBS are supported.
An explicitly empty CROSS_COMPILE selects native gcc.
Applications support Linux, WSL and MSYS2, including Windows Arm GNU tools.
MSYS2 builds modules locally using /usr/bin/gcc for host tools and Windows Arm
GCC for target code. It never invokes WSL. Install native host prerequisites:
  pacman -S --needed gcc python make bison flex bc diffutils cpio openssl-devel
The pinned kernel receives MSYS2 host-tool fixes; target code/config is unchanged.
Defaults under archive/ (or LLAMA_DEPS_DIR):
  gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/bin
  linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9 (MSYS2 adds -msys)
Project archive/config.gz is imported only if the default kernel tree has no .config.
  Expected kernel release: 6.12.11-g0fd834169474
Linux defaults to the .tar.xz toolchain; MSYS2 defaults to the matching
mingw-w64-i686 toolchain from a .zip archive.
Missing kernel build outputs trigger olddefconfig and an Image/modules build.
--check never extracts, imports configs or builds. Explicit options win.
This script does not update BUILD_ID, install dependencies or access the board.
USAGE
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 2
}

target=app
target_set=false
check_only=false
toolchain_bin=${TOOLCHAIN_BIN:-}
cross_prefix=${CROSS_COMPILE-}
prefix_set=${CROSS_COMPILE+x}
kernel_directory=${KDIR:-}
kernel_config=${KERNEL_CONFIG:-}
expected_kernel_release=${KERNEL_RELEASE:-}
build_jobs=${BUILD_JOBS:-4}
make_command=${MAKE:-make}
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        app|module)
            [[ "$target_set" == false ]] || fail 'Choose one target: app or module.'
            target=$1
            target_set=true
            shift
            ;;
        --check) check_only=true; shift ;;
        --toolchain-bin|--cross-prefix|--kdir|--kernel-config|--kernel-release|--jobs)
            (($# >= 2)) || fail "Missing value for $1"
            [[ "$2" != --* ]] || fail "Missing value for $1"
            case "$1" in
                --toolchain-bin) toolchain_bin=$2; [[ -n "$toolchain_bin" ]] || fail 'Empty toolchain directory.' ;;
                --cross-prefix) cross_prefix=$2; prefix_set=x ;;
                --kdir) kernel_directory=$2; [[ -n "$kernel_directory" ]] || fail 'Empty kernel directory.' ;;
                --kernel-config) kernel_config=$2; [[ -n "$kernel_config" ]] || fail 'Empty kernel config path.' ;;
                --kernel-release) expected_kernel_release=$2; [[ -n "$expected_kernel_release" ]] || fail 'Empty kernel release.' ;;
                --jobs) build_jobs=$2 ;;
            esac
            shift 2
            ;;
        *) fail "Unknown argument: $1" ;;
    esac
done
[[ "$build_jobs" =~ ^[1-9][0-9]*$ ]] || fail '--jobs/BUILD_JOBS must be a positive integer.'

case "$(uname -s)" in
    MSYS*|MINGW*) host=msys ;;
    Linux*)
        host=linux
        if [[ -n "${WSL_INTEROP:-}${WSL_DISTRO_NAME:-}" || "$(uname -r)" == *[Mm]icrosoft* ]]; then
            host=wsl
        fi
        ;;
    *) fail 'Supported hosts: Linux, WSL and MSYS2.' ;;
esac
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)

shell_path() {
    local supplied_path=$1
    if [[ "$supplied_path" =~ ^[A-Za-z]:[/\\] ]]; then
        case "$host" in
            wsl) wslpath -u "$supplied_path" ;;
            msys) cygpath -u "$supplied_path" ;;
            *) fail "Use a Linux path on this host: $supplied_path" ;;
        esac
    else
        printf '%s\n' "$supplied_path"
    fi
}

archive_root=${LLAMA_DEPS_DIR:-$project_root/archive}
archive_root=$(shell_path "$archive_root")
archive_root=$(cd -- "$archive_root" 2>/dev/null && pwd -P || printf '%s\n' "$archive_root")
project_archive_root=$project_root/archive
archive_toolchain=$archive_root/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu
if [[ "$host" == msys ]]; then
    archive_toolchain=$archive_root/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu
    if [[ -z "$toolchain_bin" && ( -z "$prefix_set" || "$cross_prefix" == aarch64-none-linux-gnu- ) ]]; then
        if [[ ! -d "$archive_toolchain/bin" && -f "$archive_toolchain.zip" ]]; then
            [[ "$check_only" == false ]] || fail 'Extract the Windows toolchain first: /usr/bin/python3 -B tools/prepare_deps.py --component toolchain'
            /usr/bin/python3 -B "$project_root/tools/prepare_deps.py" --cache-dir "$archive_root" --component toolchain
        fi
        if [[ -d "$archive_toolchain/bin" ]]; then toolchain_bin=$archive_toolchain/bin; fi
    fi
fi
if [[ "$target" == module ]]; then
    default_kernel_directory=$archive_root/linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9
    if [[ "$host" == msys ]]; then default_kernel_directory+=-msys; fi
    if [[ -z "$kernel_directory" ]]; then
        kernel_directory=$default_kernel_directory
    fi
fi
if [[ "$host" != msys && -z "$toolchain_bin" && ( -z "$prefix_set" || "$cross_prefix" == aarch64-none-linux-gnu- ) ]]; then
    if [[ -d "$archive_toolchain" ]]; then
        toolchain_bin=$archive_toolchain/bin
    elif [[ -f "$archive_toolchain.tar.xz" ]]; then
        if [[ "$check_only" == true ]]; then
            printf 'Toolchain archive: %s.tar.xz\n' "$archive_toolchain"
            fail 'Toolchain is not extracted. Verify and extract the toolchain with python3 -B tools/prepare_deps.py --component toolchain, or rerun this command without --check.'
        fi
        command -v tar >/dev/null 2>&1 || fail 'tar is required to extract the archived Linux toolchain.'
        printf 'Extracting Linux toolchain: %s.tar.xz\n' "$archive_toolchain"
        tar -xf "$archive_toolchain.tar.xz" -C "$archive_root"
        toolchain_bin=$archive_toolchain/bin
    fi
fi
if [[ "$target" == module ]]; then
    [[ -d "$kernel_directory" || "$kernel_directory" =~ ^[A-Za-z]:[/\\] ]] || fail "Kernel directory does not exist: $kernel_directory. Extract the matching linux-socfpga source archive or pass --kdir DIR."
fi

if [[ -n "$toolchain_bin" ]]; then
    toolchain_bin=$(shell_path "$toolchain_bin")
    [[ -d "$toolchain_bin" ]] || fail "Toolchain directory does not exist: $toolchain_bin"
    toolchain_bin=$(cd -- "$toolchain_bin" && pwd -P)
fi
if [[ -n "$prefix_set" ]]; then
    prefixes=("$(shell_path "$cross_prefix")")
else
    prefixes=(aarch64-none-linux-gnu- aarch64-linux-gnu-)
    if [[ "$(uname -m)" == aarch64 ]]; then prefixes+=(""); fi
fi

compiler=
selected_prefix=
for candidate_prefix in "${prefixes[@]}"; do
    if [[ -n "$toolchain_bin" ]]; then
        [[ "$candidate_prefix" != */* ]] || fail 'Use a tool prefix without directories with --toolchain-bin.'
        candidate_prefix=$toolchain_bin/$candidate_prefix
    fi
    for suffix in '' .exe; do
        candidate=$(command -v "${candidate_prefix}gcc${suffix}" 2>/dev/null || true)
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            compiler=$candidate
            selected_prefix=$candidate_prefix
            break 2
        fi
    done
done
[[ -n "$compiler" ]] || fail 'AArch64 GCC not found. Set --toolchain-bin DIR and optionally --cross-prefix PREFIX, or add the compiler bin directory to PATH.'
if [[ "$compiler" != /* ]]; then
    compiler=$(cd -- "$(dirname -- "$compiler")" && printf '%s/%s\n' "$PWD" "$(basename -- "$compiler")")
fi
selected_prefix=${compiler%gcc.exe}
selected_prefix=${selected_prefix%gcc}

if [[ "$target" == module && "$host" != msys && "$compiler" == *.exe ]]; then
    fail 'Kernel modules require a Linux-hosted compiler and Linux kernel build tools. Select a Linux toolchain inside WSL with --toolchain-bin; adding .exe only handles Windows executable lookup.'
fi
if [[ "$host" == wsl && "$compiler" == *.exe ]]; then
    windows_project=$(wslpath -w "$project_root")
    [[ "$windows_project" =~ ^[A-Za-z]: ]] || fail 'Keep the project on a Windows drive when using a Windows compiler from WSL.'
fi
compiler_target=$("$compiler" -dumpmachine)
compiler_target=${compiler_target//$'\r'/}
[[ "$compiler_target" == aarch64* ]] || fail "Expected an AArch64 compiler, got: $compiler_target"
compiler_version=$("$compiler" --version)
command -v "$make_command" >/dev/null 2>&1 || fail "GNU Make not found: $make_command"
printf 'Host: %s\nCompiler: %s\nTarget: %s\nVersion: %s\n' \
    "$host" "$compiler" "$compiler_target" "${compiler_version%%$'\n'*}"

if [[ "$target" == module ]]; then
    kernel_directory=$(shell_path "$kernel_directory")
    [[ -d "$kernel_directory" ]] || fail "Kernel directory does not exist: $kernel_directory"
    kernel_directory=$(cd -- "$kernel_directory" && pwd -P)
    if [[ "$kernel_directory" == "$default_kernel_directory" ]]; then
        kernel_config=${kernel_config:-$project_archive_root/config.gz}
        expected_kernel_release=${expected_kernel_release:-6.12.11-g0fd834169474}
    fi
    if [[ -n "$kernel_config" ]]; then kernel_config=$(shell_path "$kernel_config"); fi
    [[ -s "$kernel_directory/Makefile" ]] || fail "Kernel Makefile missing: $kernel_directory/Makefile"
    kernel_prepare=false
    missing_inputs=()
    for required_file in .config include/generated/autoconf.h include/config/kernel.release Module.symvers; do
        if [[ ! -s "$kernel_directory/$required_file" ]]; then
            kernel_prepare=true
            missing_inputs+=("$required_file")
        fi
    done
    if [[ "$kernel_directory/.config" -nt "$kernel_directory/Module.symvers" ]]; then
        kernel_prepare=true
    fi
    if [[ "$host" == msys && -s "$kernel_directory/.config" ]]; then
        configured_compiler=$(sed -n 's/^CONFIG_CC_VERSION_TEXT="\(.*\)"$/\1/p' "$kernel_directory/.config")
        current_compiler=${compiler_version%%$'\n'*}
        current_compiler=${current_compiler//$'\r'/}
        if [[ "$configured_compiler" != "$current_compiler" ]]; then
            kernel_prepare=true
            missing_inputs+=(compiler-version-changed)
        fi
    fi
    if [[ "$check_only" == true && "$kernel_prepare" == true ]]; then
        printf 'Kernel tree: %s\nInitial config: %s\nMissing inputs: %s\n' \
            "$kernel_directory" "${kernel_config:-not supplied}" "${missing_inputs[*]:-configuration newer than symbol file}"
        fail 'Kernel preparation is required. Run without --check to import the initial config if needed and build Image/modules before the driver.'
    fi
    msys_make=()
    if [[ "$host" == msys ]]; then
        for required_tool in /usr/bin/gcc /usr/bin/python3 bison flex bc cmp cpio; do
            command -v "$required_tool" >/dev/null 2>&1 ||
                fail "Missing MSYS2 host tool: $required_tool. Run: pacman -S --needed gcc python make bison flex bc diffutils cpio openssl-devel"
        done
        msys_make=(HOSTCC=/usr/bin/gcc HOSTCXX=/usr/bin/g++)
        patch_options=()
        if [[ "$check_only" == true ]]; then patch_options+=(--check); fi
        /usr/bin/python3 -B "$project_root/tools/prepare_msys_kernel.py" "$kernel_directory" "${patch_options[@]}"
    fi
    if [[ "$check_only" == false ]]; then
        kernel_make=("$make_command" -C "$kernel_directory" ARCH=arm64 "CROSS_COMPILE=$selected_prefix" "${msys_make[@]}")
        kernel_identity=()
        if [[ "$kernel_prepare" == true ]]; then
            for required_tool in gcc bison flex bc; do
                command -v "$required_tool" >/dev/null 2>&1 || fail "Kernel build tool missing: $required_tool. Install Linux dependencies: sudo apt-get install build-essential bison flex bc libssl-dev libelf-dev dwarves"
            done
            if [[ ! -e "$kernel_directory/.config" ]]; then
                [[ -n "$kernel_config" && -s "$kernel_config" ]] || fail 'Initial kernel config missing. Supply archive/config.gz for the default tree, or --kernel-config FILE.'
                config_temporary=$(mktemp "$kernel_directory/.config.build-sw.XXXXXX")
                if [[ "$kernel_config" == *.gz ]]; then
                    if ! gzip -dc -- "$kernel_config" > "$config_temporary"; then
                        rm -f -- "$config_temporary"
                        fail "Cannot decompress kernel config: $kernel_config"
                    fi
                else
                    cp -- "$kernel_config" "$config_temporary"
                fi
                if ! grep -q '^CONFIG_MODULES=y$' "$config_temporary"; then
                    rm -f -- "$config_temporary"
                    fail 'The supplied kernel configuration must enable CONFIG_MODULES=y.'
                fi
                mv -- "$config_temporary" "$kernel_directory/.config"
                printf 'Imported kernel config: %s\n' "$kernel_config"
            fi
            [[ -s "$kernel_directory/.config" ]] || fail 'Existing kernel .config is empty; supply a valid matching configuration.'
            "${kernel_make[@]}" olddefconfig
        fi
        if [[ -n "$expected_kernel_release" ]]; then
            base_kernel_release=$("${kernel_make[@]}" -s --no-print-directory LOCALVERSION= kernelrelease)
            case "$expected_kernel_release" in
                "$base_kernel_release"*) kernel_identity=("LOCALVERSION=${expected_kernel_release#"$base_kernel_release"}") ;;
                *) fail "Kernel configuration produces $base_kernel_release, incompatible with expected release $expected_kernel_release." ;;
            esac
            kernel_make+=("${kernel_identity[@]}")
        fi
        computed_kernel_release=$("${kernel_make[@]}" -s --no-print-directory kernelrelease)
        if [[ -n "$expected_kernel_release" && "$computed_kernel_release" != "$expected_kernel_release" ]]; then
            fail "Kernel release mismatch: $computed_kernel_release; expected $expected_kernel_release."
        fi
        if [[ ! -s "$kernel_directory/include/config/kernel.release" ]] || \
            [[ "$(cat -- "$kernel_directory/include/config/kernel.release")" != "$computed_kernel_release" ]]; then
            kernel_prepare=true
        fi
        if [[ "$host" == msys ]]; then
            # External-module builds do not rebuild fixdep after host patches.
            "${kernel_make[@]}" scripts_basic
        fi
        if [[ "$kernel_prepare" == true ]]; then
            printf 'Building target kernel prerequisites: %s (%s jobs)\n' "$computed_kernel_release" "$build_jobs"
            "${kernel_make[@]}" -j "$build_jobs" Image modules
        fi
    fi
    for required_file in .config include/generated/autoconf.h include/config/kernel.release Module.symvers; do
        [[ -s "$kernel_directory/$required_file" ]] || fail "Kernel build input missing or empty after preparation: $kernel_directory/$required_file"
    done
    actual_kernel_release=$(cat -- "$kernel_directory/include/config/kernel.release")
    if [[ -n "$expected_kernel_release" && "$actual_kernel_release" != "$expected_kernel_release" ]]; then
        fail "Kernel release mismatch: $actual_kernel_release; expected $expected_kernel_release."
    fi
    printf 'Kernel tree: %s\nKernel release: %s\n' "$kernel_directory" "$(cat -- "$kernel_directory/include/config/kernel.release")"
fi
if [[ "$check_only" == true ]]; then
    printf 'Preflight passed; no build performed.\n'
    exit 0
fi

if [[ "$target" == app ]]; then
    "$make_command" -B -C "$project_root/sw" "CC=\"$compiler\"" "CROSS_COMPILE=$selected_prefix"
    printf 'Application: %s/sw/run_fpga\n' "$project_root"
else
    "$make_command" -C "$project_root/sw" module "KDIR=$kernel_directory" ARCH=arm64 "CROSS_COMPILE=$selected_prefix" "${kernel_identity[@]}" "${msys_make[@]}"
    printf 'Kernel module: %s/sw/kernel/cls_classifier64.ko\n' "$project_root"
fi
