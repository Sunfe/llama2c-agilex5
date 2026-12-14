# llama2.c on Terasic DE25-Standard

This project ports llama2.c to the Agilex 5E FPGA/HPS system on the Terasic DE25-Standard development board. It uses **TinyStories 15M FP32** for text generation and has completed end-to-end text generation on the board.

The FPGA executes inference and sampling. The ARM HPS prepares the model, tokenizes the prompt, submits complete requests through the Linux driver, and decodes returned tokens into text for token-by-token output. The project includes the hardware design, AArch64 application, Linux kernel module, and build and packaging scripts.

Choose a workflow:

- **Run prebuilt files:** suitable for a quick demo.
- **Build from source:** suitable for further development.

## 1. Prerequisites

### 1.1 Running the prebuilt package

- A Terasic DE25-Standard board, USB-Blaster/JTAG connection, serial terminal, and network connection.
- Quartus Programmer 25.1.1 with Agilex 5 support installed on the host computer.

### 1.2 Building from source

- A complete build uses Windows Quartus with either native MSYS2 or WSL. Native Linux supports software builds; see Section 3.7.
- Quartus 25.1.1.
- An ARM cross-compilation toolchain.

### 1.3 Path conventions

Set the project location in **WSL Bash on the host computer**. Run subsequent host-side Bash commands in the same terminal. Set the variable again when opening a new terminal:

```bash
export PROJECT_ROOT=$PWD #"YOUR PATH OF llama2c-agilex5"
```

Replace this value with your actual project path. This document uses `$PROJECT_ROOT/archive` for dependencies, `$PROJECT_ROOT/models` for model inputs, and `$PROJECT_ROOT/dist` for delivery files. `PROJECT_ROOT` expands paths in the commands shown here; the build scripts locate the project from their own location.

For software-only builds on native Linux, if the project is actually in your home directory, you can use `export PROJECT_ROOT="$HOME/llama2c-agilex5"`. A complete SOF build still requires the project to be on a Windows drive.

After logging in to the board, `$HOME` refers to **the current board user's home directory**. The runtime ZIP extracts to `$HOME/llama2-agilex5`, while the host source directory is named `llama2c-agilex5`. These directories serve different purposes. Keep the normal meaning of `$HOME` and use `PROJECT_ROOT` to specify the source location.

## 2. Quick Start

### 2.1 Program the FPGA SOF

- On the host computer, open Quartus Programmer, select the USB-Blaster/JTAG connection, and program `golden_top_hps.sof` from the matching runtime artifact set. For this project's outputs, the file is at `$PROJECT_ROOT/dist/golden_top_hps.sof`.
- Interrupt automatic boot in the serial terminal to enter the board's U-Boot console, then configure the memory available to Linux.

```text
bridge enable
mmc rescan
fatload mmc 0:1 ${kernel_addr_r} Image
fatload mmc 0:1 ${fdt_addr_r} socfpga_agilex5_de25s.dtb
setenv bootargs 'console=ttyS0,115200 root=/dev/mmcblk0p2 rw rootwait mem=896M'
booti ${kernel_addr_r} - ${fdt_addr_r}
```

### 2.2 Copy the runtime package to DE25-Standard

Run the following in **WSL Bash on the host computer**. This example assumes the runtime package is in the project's `dist/` directory, the board user is `terasic`, and its IP address is `192.168.2.110`:

```bash
scp "$PROJECT_ROOT/dist/llama2-agilex5-board.zip" terasic@192.168.2.110:~/
ssh terasic@192.168.2.110
```

Replace the user name and IP address as needed. The remote `:~/` denotes the board user's home directory. You can also upload the ZIP there using FileZilla or another SFTP application. Extracting the ZIP does not configure the FPGA; complete Section 2.1 before running inference.

### 2.3 Run on the board

Run these commands in **the board's Bash shell after logging in over SSH**. If the required tools are missing, install them first:

```bash
sudo apt-get update &&
sudo apt-get install -y kmod util-linux unzip
```

Extract, verify, and run:

```bash
unzip -q -o "$HOME/llama2-agilex5-board.zip" -d "$HOME" &&
(
  cd "$HOME/llama2-agilex5" &&
  sha256sum -c SHA256SUMS &&
  sudo -v &&
  sudo bash "$HOME/llama2-agilex5/run.sh" -i 'Once upon a time' -n 32 -t 0.8 -p 0.9 -s 17 2>/dev/null
)
```

The package's `SHA256SUMS` uses relative file names, so verification must run inside the extracted directory. The parentheses limit the directory change to a subshell. All checks should report `OK`; the application runs only after verification succeeds. `sudo -v` handles authentication in advance. After initialization, the final command streams decoded text token by token and hides stderr diagnostics.

`-n` is the total position limit, including the prompt, with a maximum of 256. `-t` sets the sampling temperature, `-p` sets the top-p threshold, and `-s` sets the random seed. The current hardware supports the fixed TinyStories 15M FP32 model.

To retain diagnostics, run:

```bash
sudo -v &&
sudo bash "$HOME/llama2-agilex5/run.sh" -i 'Once upon a time' -n 32 -t 0.8 -p 0.9 -s 17 2>"$HOME/llama2-agilex5/run_fpga.stderr"
```

## 3. Build from Source

### 3.1 Prepare build dependencies and the toolchain

Run the following in **WSL Ubuntu on the host computer**. Native Ubuntu/Debian can be used for software builds. First set `PROJECT_ROOT` as described in Section 1.3.

```bash
sudo apt-get update &&
sudo apt-get install -y \
  build-essential python3 bison flex bc libssl-dev libelf-dev \
  dwarves tar xz-utils curl openssh-client util-linux
```

```bash
mkdir -p "$PROJECT_ROOT/archive" &&
curl --fail --location --retry 3 \
  -o "$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz" \
  'https://developer.arm.com/-/media/Files/downloads/gnu/11.2-2022.02/binrel/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz'
```

```bash
printf '%s  %s\n' \
  '52dbac3eb71dbe0916f60a8c5ab9b7dc9b66b3ce513047baa09fae56234e53f3' \
  "$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz" | sha256sum -c - &&
tar -xf "$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz" \
  -C "$PROJECT_ROOT/archive" &&
"$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/bin/aarch64-none-linux-gnu-gcc" --version
```

The unified build entry point and `tools/build_sw.sh` on WSL/Linux use this toolchain by default.

**MSYS2 native toolchain (no WSL):** Use the Windows-hosted ZIP from [Arm GitLab](https://gitlab.arm.com/api/v4/projects/tooling%2Fgnu-toolchains-for-arm/packages/generic/gnu-toolchain/11.2-2022.02/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu.zip). Run the following in MSYS2 after installing the host dependencies in Section 3.7; adjust `PROJECT_ROOT` to your checkout. This downloads into `archive/`, verifies the GitLab archive SHA256, extracts it with the project helper, and checks the compiler version.

```bash
export PROJECT_ROOT="/c/data/wksp/llama2c-agilex5"
mkdir -p "$PROJECT_ROOT/archive" &&
curl --fail --location --retry 3 \
  -o "$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu.zip" \
  'https://gitlab.arm.com/api/v4/projects/tooling%2Fgnu-toolchains-for-arm/packages/generic/gnu-toolchain/11.2-2022.02/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu.zip' &&
printf '%s  %s\n' \
  '5dc77fe019f9fb2571548129b0ccc1d963a30355c68050929ad5023b98e4117f' \
  "$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu.zip" | sha256sum -c - &&
/usr/bin/python3 -B "$PROJECT_ROOT/tools/prepare_deps.py" --cache-dir "$PROJECT_ROOT/archive" --component toolchain &&
"$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu/bin/aarch64-none-linux-gnu-gcc.exe" --version
```

If you download the ZIP in a browser, save it under `$PROJECT_ROOT/archive/` with its original filename. No manual extraction is needed: `bash "$PROJECT_ROOT/tools/build.sh"` verifies and extracts it automatically. The SHA256 above is paired with the Arm GitLab download. To download all four inputs, use `/usr/bin/python3 -B "$PROJECT_ROOT/tools/download_inputs.py" --host msys`.

### 3.2 Prepare the matching Linux SoCFPGA sources

This project is pinned to commit `0fd8341694741e86e61bd570447d32f23a6d63c9`, targeting board kernel release `6.12.11-g0fd834169474`. If the complete archive already exists, skip the download and verify it in Section 3.3.

```bash
mkdir -p "$PROJECT_ROOT/archive" &&
curl --fail --location --retry 3 --connect-timeout 30 \
  --output "$PROJECT_ROOT/archive/linux-socfpga-0fd834169474.tar.gz" \
  'https://codeload.github.com/altera-fpga/linux-socfpga/tar.gz/0fd8341694741e86e61bd570447d32f23a6d63c9'
```

The build scripts verify and extract the kernel archive. A file's presence does not establish that its download is complete. If verification fails, replace it with a complete file before continuing the build.

### 3.3 Prepare the model and tokenizer

Skip the corresponding download if a complete file already exists, but still verify it:

```bash
mkdir -p "$PROJECT_ROOT/models" &&
curl --fail --location --retry 3 \
  -o "$PROJECT_ROOT/models/stories15M.bin" \
  'https://huggingface.co/karpathy/tinyllamas/resolve/main/stories15M.bin' &&
curl --fail --location --retry 3 \
  -o "$PROJECT_ROOT/models/tokenizer.bin" \
  'https://raw.githubusercontent.com/karpathy/llama2.c/350e04fe35433e6d2941dce5a1f53308f87058eb/tokenizer.bin'
```

Verify the input files from Sections 3.2 and 3.3:

```bash
printf '%s  %s\n' \
  '3892f644fec45bb002ee2cc162b7cc05f233f1c1a845d44531caab3ed77f7749' \
  "$PROJECT_ROOT/archive/linux-socfpga-0fd834169474.tar.gz" \
  'cd590644d963867a2b6e5a1107f51fad663c41d79c149fbecbbb1f95fa81f49a' \
  "$PROJECT_ROOT/models/stories15M.bin" \
  '50a52ef822ee9e83de5ce9d0be0a025a773d019437f58b5ff9dcafb063ece361' \
  "$PROJECT_ROOT/models/tokenizer.bin" | sha256sum -c -
```

All results should be `OK`. The verification command uses expanded absolute paths and can run from any working directory. Before building, the directory should contain:

```text
llama2c-agilex5/
├── archive/
│   ├── config.gz
│   ├── gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz
│   ├── gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/
│   └── linux-socfpga-0fd834169474.tar.gz
└── models/
    ├── stories15M.bin
    └── tokenizer.bin
```

**One-command downloading for Sections 3.1–3.3 is also available:**

```bash
python3 -B "$PROJECT_ROOT/tools/download_inputs.py"
```

### 3.4 Run a complete build with one command

Before building, close Quartus, Platform Designer, and their related Java processes. Return to **WSL Bash on the host computer**, confirm that the project variable from Section 1.3 is set, and run:

```bash
bash "$PROJECT_ROOT/tools/build.sh"
```

The default `all` target performs these steps in order:

1. Prepare the cross-compiler and pinned Linux kernel sources.
2. Update and check BUILD_ID, generate Qsys/PLL files, and compile the SOF.
3. Merge the project's SPL hex into `golden_top_hps.sof`.
4. Prepare the kernel build outputs and compile `cls_classifier64.ko`.
5. Cross-compile the AArch64 application `sw/run_fpga`.
6. Verify build records and generate the runtime ZIP, HPS SOF, and checksum manifest under `dist/`.

The first kernel build prepares generated headers and symbol version information required by the module. Later builds reuse them when valid. Before programming the SOF, review Quartus fitter, timing, and physical-check reports. Successful packaging alone does not establish timing closure.

After completion, deploy the files in `dist/` using Section 2. The build script does not automatically program the board through JTAG or run inference over SSH.

### 3.5 Individual build targets (optional)

```bash
bash "$PROJECT_ROOT/tools/build.sh" prepare     # Download or reuse the compiler and kernel sources
bash "$PROJECT_ROOT/tools/build.sh" sof         # Update BUILD_ID, compile SOF, and merge HPS/SPL
bash "$PROJECT_ROOT/tools/build.sh" ko          # Prepare kernel outputs and build the module
bash "$PROJECT_ROOT/tools/build.sh" app         # Cross-compile the AArch64 application
bash "$PROJECT_ROOT/tools/build.sh" package     # Verify build records and package artifacts
bash "$PROJECT_ROOT/tools/build.sh" --help
```

For a complete delivery, follow the order `sof → ko → app → package`. Changes to sources, BUILD_ID, or outputs require rebuilding the affected targets. Local build records are stored in `.build/`.

### 3.6 Dependency paths and configuration

Compiler and Linux source archives, along with their extracted directories, use the project's `archive/` directory by default:

```text
<project>/archive/
├── config.gz
├── gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz
├── gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/
├── linux-socfpga-0fd834169474.tar.gz
└── linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9/
```

Missing archives are downloaded into `archive/` with `curl`, checked against SHA256, and extracted. Existing usable directories are reused. Archives and extracted trees are ignored by Git and do not require Git LFS. The kernel configuration `archive/config.gz` remains a versioned project input.

| Setting | Command-line option | Environment variable | Default |
| --- | --- | --- | --- |
| Quartus directory | `--quartus-root` | `QUARTUS_ROOTDIR` | `/mnt/c/altera_pro/25.1.1/quartus` |
| Dependency directory | `--deps-dir` | `LLAMA_DEPS_DIR` | Project `archive/` directory |
| Compiler bin directory | `--toolchain-bin` | `TOOLCHAIN_BIN` | GCC 11.2-2022.02 under `archive/` |
| Cross-compiler prefix | `--cross-prefix` | `CROSS_COMPILE` | `aarch64-none-linux-gnu-` |
| Kernel source directory | `--kdir` | `KDIR` | Pinned Linux SoCFPGA tree under `archive/` |
| Kernel build parallelism | `--jobs` | `BUILD_JOBS` | `4` |

Command-line options take precedence over environment variables. For example:

```bash
bash "$PROJECT_ROOT/tools/build.sh" \
  --quartus-root "/mnt/c/altera_pro/25.1.1/quartus" \
  --deps-dir "$PROJECT_ROOT/archive" \
  --jobs 4
```

If the compiler and kernel sources are already extracted and prepared, you can specify their directories explicitly. The example below uses the project's default locations; replace the paths when using other locations. `--kdir` must point to an existing source directory, not an archive file:

```bash
bash "$PROJECT_ROOT/tools/build.sh" \
  --quartus-root "/mnt/c/altera_pro/25.1.1/quartus" \
  --toolchain-bin "$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/bin" \
  --cross-prefix aarch64-none-linux-gnu- \
  --kdir "$PROJECT_ROOT/archive/linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9"
```

Explicit compiler or kernel paths skip downloads for the corresponding dependency. The kernel source commit is pinned to `0fd8341694741e86e61bd570447d32f23a6d63c9`. On WSL/Linux, use a Linux-hosted compiler. On MSYS2, use the Windows-hosted AArch64 Linux compiler and MSYS2 host tools described below.

The module build imports `archive/config.gz` only when the kernel tree has no `.config`. An existing `.config` is retained and must match the board kernel. For offline preparation, place the matching archives in `archive/`, then run `bash "$PROJECT_ROOT/tools/build.sh" prepare`. Download URLs and expected hashes are defined in `tools/prepare_deps.py`.

### 3.7 Entry points for different host environments

| Host environment | Supported workflow |
| --- | --- |
| WSL Ubuntu | Complete build using Windows Quartus and Linux build tools |
| Windows PowerShell | Invoke the complete build through WSL |
| MSYS2 Bash | Native SOF, KO and application builds using Windows Quartus, Windows Arm GCC and MSYS2 host tools |
| Native Linux | Dependency preparation, KO/application builds, and packaging; the current SOF helper requires Windows Quartus |

**Windows PowerShell:** The variable below contains a WSL path, and `wsl.exe` invokes Bash.

```powershell
$LlamaProjectWsl = '/mnt/c/data/wksp/llama2c-agilex5'
wsl.exe --exec bash "$LlamaProjectWsl/tools/build.sh"
```

**Native MSYS2 Bash (no WSL):** Use a real MSYS2 installation, not Git Bash. Install the host tools once:

```bash
pacman -S --needed gcc python make bison flex bc diffutils cpio openssl-devel tar curl util-linux
```

If pacman updates the MSYS2 runtime, close all MSYS2 terminals and reopen one before building. Use `/usr/bin/gcc` for kernel host tools; the scripts select it automatically, even in a MINGW64 terminal.

```bash
export PROJECT_ROOT="/c/data/wksp/llama2c-agilex5"
cd "$PROJECT_ROOT"
/usr/bin/python3 -B tools/download_inputs.py --host msys
bash tools/build.sh
```

The MSYS2 default Quartus path is `/c/altera_pro/25.1.1/quartus`. The dependency scripts select and SHA256-check `gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu.zip` in `archive/`; the Linux-hosted `.tar.xz` cannot run natively on Windows. Both toolchains target AArch64 Linux. `--host linux` remains available in the downloader when preparing inputs for Linux/WSL.

To reuse an installed Windows-hosted AArch64 Linux compiler, specify its actual `bin` directory:

```bash
bash tools/build.sh --toolchain-bin "/c/path/to/windows-arm-toolchain/bin"
```

The MSYS2 kernel tree is extracted into `archive/linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9-msys`, separately from the Linux/WSL tree. Before extraction, the script enables NTFS directory case sensitivity to preserve Linux filenames that differ only in case. If Windows refuses this operation, follow the reported `fsutil`/directory instructions; do not extract the kernel into a case-insensitive directory.

The KO is compiled from source locally. First use also builds the matching kernel's `Image` and modules to generate `Module.symvers`; this can take substantial time and disk space. The helper applies checked, idempotent fixes to the pinned kernel's host tools for Windows dependency paths, CRLF dependency files and executable suffixes. It does not substitute a prebuilt KO. Keep project, compiler and kernel paths free of spaces, and use separate kernel build directories for MSYS2 and Linux/WSL. See `tools/prepare_msys_kernel.py` for the exact host-tool changes.

The PowerShell example above still uses the default WSL distribution. To use MSYS2 instead, open an MSYS2 terminal and run the native commands above. Set variables separately in each terminal.

**Native Linux software build:** This example assumes the sources are actually in your home directory.

```bash
export PROJECT_ROOT="$HOME/llama2c-agilex5"
bash "$PROJECT_ROOT/tools/build.sh" ko &&
bash "$PROJECT_ROOT/tools/build.sh" app
```

Source-build packaging also requires matching SOF outputs and valid build records. If you have a compatible HPS SOF and software binaries without those records, use the prebuilt packaging command in Section 4.

## 4. Package Existing Prebuilt Files (Optional)

A successful complete build in Section 3.4 already includes packaging, so you can skip this section.

In **WSL/Linux Bash on the host computer**, set `PROJECT_ROOT` to the actual project location as described in Section 1.3, then run:

```bash
python3 -B "$PROJECT_ROOT/tools/package_board.py" --prebuilt \
  --sof "$PROJECT_ROOT/hw/ghrd/output_files/golden_top_hps.sof" \
  --module "$PROJECT_ROOT/dist/cls_classifier64.ko" \
  --app "$PROJECT_ROOT/sw/run_fpga" \
  --model "$PROJECT_ROOT/models/stories15M.bin" \
  --tokenizer "$PROJECT_ROOT/models/tokenizer.bin"
```

The existing KO is currently at `dist/cls_classifier64.ko`, so the command specifies that path explicitly. A source build produces `sw/kernel/cls_classifier64.ko`; replace the module path when using newly built outputs.

The outputs are written to `$PROJECT_ROOT/dist/`: `golden_top_hps.sof`, `llama2-agilex5-board.zip`, and `SHA256SUMS`. Deploy this artifact set as described in Section 2.

Prebuilt mode checks the input files, AArch64 ELF headers, module name and kernel release, and model geometry and size, and records SHA256 checksums. Use a matching SOF, KO, and application set already validated on the board. This mode does not require source-build records or claim verified source provenance. Normal source builds use the `package` target in Section 3.5, which requires `.build/sof.json`, `.build/ko.json`, and `.build/app.json` to match the current sources and outputs.

## 5. Project Structure

```text
hw/ghrd/                 Quartus project, RTL, Qsys systems, IP, and SPL hex
sw/                      AArch64 application source
sw/kernel/               cls_classifier64 kernel module source
tools/build.sh           Unified build entry point
tools/download_inputs.py Download and verify toolchain, kernel archive, model, and tokenizer
tools/package_board.py   Verified-source-build and prebuilt packaging
tools/run_board.sh       Board checks, driver loading, and application launch
archive/config.gz        Versioned board kernel configuration
run.sh                   Text-generation entry point in the runtime package
models/                  Local model and tokenizer inputs
dist/                    Generated delivery files
```

## 6. Troubleshooting

- **No text appears:** replace `2>/dev/null` with `2>"$HOME/llama2-agilex5/run_fpga.stderr"` and inspect that log. Model upload and initialization happen before token output; stderr redirection may also hide errors.
- **Kernel module mismatch:** from the extracted runtime directory, check `uname -r` and `modinfo "$HOME/llama2-agilex5/sw/kernel/cls_classifier64.ko"`. Use the matching BSP and module. Renaming a KO does not change its internal module name or vermagic.
- **Insufficient memory or incorrect boot arguments:** inspect `free -m`, `/proc/meminfo`, and `/proc/cmdline`. The runner requires more than 512 MiB `MemAvailable` and exactly one `mem=896M` argument.
- **Missing or invalid build records:** rebuild the affected target, then run `bash "$PROJECT_ROOT/tools/build.sh" package`. For existing prebuilt files, use the explicit `--prebuilt` workflow.
- **The board or shared DDR is busy, or a driver is already loaded:** identify the owning process and driver state before continuing.
- **The driver is retained after a failed request:** preserve stderr and `dmesg`. Do not force-unload the driver or immediately submit another request. Reprogram the matching HPS SOF and wait for Linux to reboot before retrying.

## 7. Acknowledgments

The software is based on Andrej Karpathy's llama2.c. The hardware project uses the Terasic DE25-Standard reference design and Agilex 5 IP.

## 8. License

Unless otherwise specified in an individual file, original contributions to this project are licensed under the **BSD 3-Clause License**
