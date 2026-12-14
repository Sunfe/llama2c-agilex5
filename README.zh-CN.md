# 在 Terasic DE25-Standard 上运行 llama2.c

本工程将 llama2.c 移植到 Terasic DE25-Standard 开发板的 Agilex 5E FPGA/HPS 系统，使用 **TinyStories 15M FP32** 模型进行文本生成，已完成板端端到端文本生成。

FPGA 执行推理和采样；ARM HPS 负责模型准备、prompt 分词、通过 Linux 驱动提交完整请求，以及将返回的 token 解码成文本并逐 token 输出。工程包含硬件设计、AArch64 应用程序、Linux 内核模块和构建、打包脚本。

可以按需求选择使用方式：

- **直接运行预编译文件**:  适用于快速demo.
- **从源码构建**：适用于深入开发.

## 1. 前置条件

### 1.1 运行预编译包

- Terasic DE25-Standard 开发板，以及 USB-Blaster/JTAG、串口终端和网络连接。
- Quartus Programmer 25.1.1

### 1.2 从源码构建前置

- Linux, windows的WSL,MSYS平台,  任选其一
- Quartus 25.1.1
- ARM交叉编译工具链

### 1.3 路径约定

在**电脑端 WSL Bash** 中设置工程位置，后续电脑端 Bash 命令在同一个终端执行。新开终端时重新设置：

```bash
export PROJECT_ROOT="YOUR PATH OF llama2c-agilex5"
```

只需将这一处改为实际工程路径。本文用 `$PROJECT_ROOT/archive` 表示依赖目录、`$PROJECT_ROOT/models` 表示模型目录、`$PROJECT_ROOT/dist` 表示交付文件目录。`PROJECT_ROOT` 用于本文命令展开路径，构建脚本仍根据自身位置定位工程。

如果仅在原生 Linux 上构建软件，且工程实际放在用户主目录下，可改为 `export PROJECT_ROOT="$HOME/llama2c-agilex5"`。完整 SOF 构建仍须使用 Windows 磁盘上的工程。

登录开发板后，`$HOME` 表示**板端当前用户的主目录**。运行 ZIP 固定解压到 `$HOME/llama2-agilex5`；电脑端源码目录名是 `llama2c-agilex5`，两者用途不同。请保留 `$HOME` 原本的含义，用 `PROJECT_ROOT` 指定源码位置。

## 2. 快速开始：运行预编译文件

### 2.1 下载 FPGA SOF

- 在电脑端打开 Quartus Programmer，选择 USB-Blaster/JTAG 连接，下载与运行包匹配的 `golden_top_hps.sof`。使用本工程产物时，文件位于 `$PROJECT_ROOT/dist/golden_top_hps.sof`。
- 在串口终端中断自动启动，进入板端 U-Boot，设置 Linux 可用内存。

```text
bridge enable
mmc rescan
fatload mmc 0:1 ${kernel_addr_r} Image
fatload mmc 0:1 ${fdt_addr_r} socfpga_agilex5_de25s.dtb
setenv bootargs 'console=ttyS0,115200 root=/dev/mmcblk0p2 rw rootwait mem=896M'
booti ${kernel_addr_r} - ${fdt_addr_r}
```

### 2.2 复制运行包到DE25-Standard

在**电脑端 WSL Bash**中执行。假设运行包位于工程的 `dist/`，开发板用户名为 `terasic`，IP 为 `192.168.2.110`：

```bash
scp "$PROJECT_ROOT/dist/llama2-agilex5-board.zip" terasic@192.168.2.110:~/
ssh terasic@192.168.2.110
```

按实际情况替换用户名和 IP。远端的 `:~/` 表示开发板用户主目录。也可通过 FileZilla 等支持 SFTP 的应用上传 ZIP 到该目录。解压 ZIP 不会配置 FPGA，运行前须完成第 2.1 节。

### 2.3 在开发板上运行

以下命令在**SSH 登录后的板端 Bash**中执行。如果缺少工具，先安装：

```bash
sudo apt-get update &&
sudo apt-get install -y kmod util-linux unzip
```

解压、校验并运行：

```bash
unzip -q -o "$HOME/llama2-agilex5-board.zip" -d "$HOME" &&
(
  cd "$HOME/llama2-agilex5" &&
  sha256sum -c SHA256SUMS &&
  sudo -v &&
  sudo bash "$HOME/llama2-agilex5/run.sh" -i 'Once upon a time' -n 32 -t 0.8 -p 0.9 -s 17 2>/dev/null
)
```

包内 `SHA256SUMS` 使用相对文件名，因此校验需在解压目录中执行；括号将目录切换限制在子 shell 内。校验应全部为 `OK`，通过后才会运行。`sudo -v` 提前完成权限认证，最后一条命令在初始化后逐 token 输出解码文本，并隐藏 stderr 诊断日志。

`-n` 是包含 prompt 在内的总位置上限，最大 256；`-t` 是采样温度，`-p` 是 Top-p 阈值，`-s` 是随机种子。当前硬件固定支持 TinyStories 15M FP32。

需要保留诊断信息时执行：

```bash
sudo -v &&
sudo bash "$HOME/llama2-agilex5/run.sh" -i 'Once upon a time' -n 32 -t 0.8 -p 0.9 -s 17 2>"$HOME/llama2-agilex5/run_fpga.stderr"
```

## 3. 从源码构建

### 3.1 准备构建依赖和工具链

以下命令在**电脑端 WSL Ubuntu**中执行；原生 Ubuntu/Debian 可用于软件构建。先按第 1.3 节设置 `PROJECT_ROOT`。

```bash
sudo apt-get update &&
sudo apt-get install -y \
  build-essential python3 bison flex bc libssl-dev libelf-dev \
  dwarves tar xz-utils curl openssh-client util-linux
```

本项目使用 Arm GCC 11.2-2022.02。下面将工具链下载、解压到工程 `archive/`，并检查同一位置的编译器版本。已有完整归档时可跳过下载，仍应校验后再解压。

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

统一构建入口和 WSL/Linux 的 `tools/build_sw.sh` 默认使用上述工具链。

**MSYS2 原生工具链（不依赖 WSL）：** 使用 [Arm GitLab 的 Windows 主机版 ZIP](https://gitlab.arm.com/api/v4/projects/tooling%2Fgnu-toolchains-for-arm/packages/generic/gnu-toolchain/11.2-2022.02/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu.zip)。先按第 3.7 节安装 MSYS2 构建依赖，再在 MSYS2 终端执行以下命令，并按实际位置调整 `PROJECT_ROOT`。命令将工具链下载到 `archive/`，校验 GitLab 归档的 SHA256，通过工程脚本解压并检查编译器版本。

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

如果使用浏览器下载，请保留 ZIP 原文件名并放入 `$PROJECT_ROOT/archive/`，无需手动解压；`bash "$PROJECT_ROOT/tools/build.sh"` 会自动校验并解压。上面的 SHA256 对应 Arm GitLab 下载源。如需一键下载全部四项输入，可执行 `/usr/bin/python3 -B "$PROJECT_ROOT/tools/download_inputs.py" --host msys`。

### 3.2 准备匹配的 Linux SoCFPGA 源码

目前terasic官方使用提交 `0fd8341694741e86e61bd570447d32f23a6d63c9`，目标板端内核 release 为 `6.12.11-g0fd834169474`。已有完整压缩包时可跳过下载，并在第 3.3 节校验。

```bash
mkdir -p "$PROJECT_ROOT/archive" &&
curl --fail --location --retry 3 --connect-timeout 30 \
  --output "$PROJECT_ROOT/archive/linux-socfpga-0fd834169474.tar.gz" \
  'https://codeload.github.com/altera-fpga/linux-socfpga/tar.gz/0fd8341694741e86e61bd570447d32f23a6d63c9'
```

构建脚本会校验并解压内核归档。仅文件存在不代表下载完整；校验失败时应替换为完整文件，再继续构建。

### 3.3 准备模型和 tokenizer

已有完整文件时可跳过对应下载，但仍需校验：

```bash
mkdir -p "$PROJECT_ROOT/models" &&
curl --fail --location --retry 3 \
  -o "$PROJECT_ROOT/models/stories15M.bin" \
  'https://huggingface.co/karpathy/tinyllamas/resolve/main/stories15M.bin' &&
curl --fail --location --retry 3 \
  -o "$PROJECT_ROOT/models/tokenizer.bin" \
  'https://raw.githubusercontent.com/karpathy/llama2.c/350e04fe35433e6d2941dce5a1f53308f87058eb/tokenizer.bin'
```

校验第 3.2、3.3 节的输入文件：

```bash
printf '%s  %s\n' \
  '3892f644fec45bb002ee2cc162b7cc05f233f1c1a845d44531caab3ed77f7749' \
  "$PROJECT_ROOT/archive/linux-socfpga-0fd834169474.tar.gz" \
  'cd590644d963867a2b6e5a1107f51fad663c41d79c149fbecbbb1f95fa81f49a' \
  "$PROJECT_ROOT/models/stories15M.bin" \
  '50a52ef822ee9e83de5ce9d0be0a025a773d019437f58b5ff9dcafb063ece361' \
  "$PROJECT_ROOT/models/tokenizer.bin" | sha256sum -c -
```

所有结果都应为 `OK`。校验命令使用展开后的完整路径，可在任意工作目录执行。构建前的目录应包含：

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

**3.1 ~ 3.3支持一键下载：**

```bash
python3 -B "$PROJECT_ROOT/tools/download_inputs.py"
```

### 3.4 一键完整构建

构建前关闭 Quartus、Platform Designer 及其相关 Java 进程。回到**PC 端 WSL Bash**，确认已设置第 1.3 节的工程变量后执行：

```bash
bash "$PROJECT_ROOT/tools/build.sh"
```

默认 `all` 目标依次执行：

1. 准备交叉编译器和固定版本的 Linux 内核源码。
2. 更新、检查 BUILD_ID，生成 Qsys/PLL 文件并编译 SOF。
3. 将工程附带的 SPL hex 合入 `golden_top_hps.sof`。
4. 准备内核构建产物，编译 `cls_classifier64.ko`。
5. 交叉编译 AArch64 应用程序 `sw/run_fpga`。
6. 核对构建记录，生成 `dist/` 下的运行 ZIP、HPS SOF 和校验清单。

首次内核构建会准备模块所需的生成头文件和符号版本信息，后续构建会在有效时复用。下载 SOF 前应查看 Quartus 的布局布线、时序和物理检查报告；打包成功本身不代表时序已经收敛。

完成后，按第 2 节使用 `dist/` 中的文件部署。构建脚本不会自动执行 JTAG 下载或 SSH 板端运行。

### 3.5 分步构建(可选)

```bash
bash "$PROJECT_ROOT/tools/build.sh" prepare     # 下载或复用编译器、内核源码
bash "$PROJECT_ROOT/tools/build.sh" sof         # 更新 BUILD_ID，编译 SOF，合入 HPS/SPL
bash "$PROJECT_ROOT/tools/build.sh" ko          # 准备内核构建产物并编译内核模块
bash "$PROJECT_ROOT/tools/build.sh" app         # 交叉编译 AArch64 应用程序
bash "$PROJECT_ROOT/tools/build.sh" package     # 校验构建记录并打包
bash "$PROJECT_ROOT/tools/build.sh" --help
```

完整交付按 `sof → ko → app → package` 顺序执行。修改源码、BUILD_ID 或产物后，需要重新构建受影响的目标。本地构建记录保存在 `.build/` 中。

### 3.6 依赖路径及可配置项

编译器、Linux 源码归档及其解压目录默认使用工程内的 `archive/`：

```text
<工程>/archive/
├── config.gz
├── gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz
├── gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/
├── linux-socfpga-0fd834169474.tar.gz
└── linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9/
```

缺少归档时，准备脚本使用 `curl` 下载到 `archive/`，验证 SHA256 后解压；已有可用目录会被复用。归档和解压目录被 Git 忽略，不需要 Git LFS。内核配置 `archive/config.gz` 作为工程输入保留在版本库中。

| 配置项 | 命令行参数 | 环境变量 | 默认值 |
| --- | --- | --- | --- |
| Quartus 路径 | `--quartus-root` | `QUARTUS_ROOTDIR` | `/mnt/c/altera_pro/25.1.1/quartus` |
| 依赖目录 | `--deps-dir` | `LLAMA_DEPS_DIR` | 工程内的 `archive/` |
| 编译器 bin 目录 | `--toolchain-bin` | `TOOLCHAIN_BIN` | `archive/` 中的 GCC 11.2-2022.02 |
| 交叉编译前缀 | `--cross-prefix` | `CROSS_COMPILE` | `aarch64-none-linux-gnu-` |
| 内核源码目录 | `--kdir` | `KDIR` | `archive/` 中固定提交的 Linux SoCFPGA 目录 |
| 内核构建并行数 | `--jobs` | `BUILD_JOBS` | `4` |

命令行参数优先于环境变量。例如：

```bash
bash "$PROJECT_ROOT/tools/build.sh" \
  --quartus-root "/mnt/c/altera_pro/25.1.1/quartus" \
  --deps-dir "$PROJECT_ROOT/archive" \
  --jobs 4
```

如果已经解压并准备好编译器和内核源码，可显式指定目录。下面使用工程默认位置；使用其他位置时替换对应路径。`--kdir` 必须指向已有源码目录，不能指向压缩包：

```bash
bash "$PROJECT_ROOT/tools/build.sh" \
  --quartus-root "/mnt/c/altera_pro/25.1.1/quartus" \
  --toolchain-bin "$PROJECT_ROOT/archive/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/bin" \
  --cross-prefix aarch64-none-linux-gnu- \
  --kdir "$PROJECT_ROOT/archive/linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9"
```

显式指定编译器或内核路径后，会跳过对应依赖的自动下载。内核源码固定提交为 `0fd8341694741e86e61bd570447d32f23a6d63c9`。WSL/Linux 编译 KO 使用 **Linux 主机版**编译器；纯 MSYS2 使用第 3.1 节的 **Windows 主机版**编译器和 MSYS2 宿主工具。

模块构建仅在内核树没有 `.config` 时导入 `archive/config.gz`；已有 `.config` 会保留，需确保它与板端内核匹配。离线准备时，可先将匹配的归档放入 `archive/`，再执行 `bash "$PROJECT_ROOT/tools/build.sh" prepare`。内核下载地址和预期哈希见 `tools/prepare_deps.py`，工具链对应信息见 `tools/toolchain_spec.py`。

### 3.7 不同主机环境的入口

| 主机环境 | 支持方式 |
| --- | --- |
| WSL Ubuntu | 调用 Windows Quartus 和 Linux 构建工具，完成完整构建 |
| Windows PowerShell | 通过 WSL 调用完整构建 |
| MSYS2 Bash | 通过 WSL 调用完整构建 |
| 原生 Linux | 准备依赖、编译 KO/应用及打包；现有 SOF 构建 helper 需要 Windows Quartus |

**Windows PowerShell：** 以下变量使用 WSL 路径，并通过 `wsl.exe` 调用 Bash。

```powershell
$LlamaProjectWsl = '/mnt/c/data/wksp/llama2c-agilex5'
wsl.exe --exec bash "$LlamaProjectWsl/tools/build.sh"
```

**MSYS2 Bash 原生构建（不依赖 WSL）：** 使用 MSYS2 安装环境，先安装宿主工具：

```bash
pacman -S --needed gcc python make bison flex bc diffutils cpio openssl-devel tar curl util-linux
```

如果安装过程中更新了 MSYS2 runtime，请关闭旧 MSYS2 终端并重新打开后再编译。脚本自动使用 `/usr/bin/gcc` 编译内核宿主工具，使用第 3.1 节的 Windows Arm GCC 编译 AArch64 目标代码。

```bash
export PROJECT_ROOT="/c/data/wksp/llama2c-agilex5"
cd "$PROJECT_ROOT" &&
/usr/bin/python3 -B tools/download_inputs.py --host msys &&
bash tools/build.sh
```

MSYS2 默认 Quartus 路径为 `/c/altera_pro/25.1.1/quartus`，工具链 ZIP 的手动下载链接、校验值和准备命令见第 3.1 节。MSYS2 内核源码与编译产物保存在 `archive/linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9-msys`，与 WSL/Linux 的内核目录分开。首次编译 KO 会先构建匹配的内核及模块以生成 `Module.symvers`，耗时较长。

上述 PowerShell 示例使用默认 WSL 发行版；如需选择发行版，可在 `wsl.exe` 后添加 `-d Ubuntu`。各终端中的变量需分别设置。

**原生 Linux 软件构建：** 以下示例假设源码实际位于用户主目录下。

```bash
export PROJECT_ROOT="$HOME/llama2c-agilex5"
bash "$PROJECT_ROOT/tools/build.sh" ko &&
bash "$PROJECT_ROOT/tools/build.sh" app
```

源码构建打包还要求匹配的 SOF 产物及有效构建记录。已有兼容 HPS SOF 和软件二进制、但缺少这些记录时，使用第 4 节的预编译打包命令。

## 4. 打包已有预编译文件(可选)

第 3.4 节完整构建成功后已自动打包，可跳过本节。

在**PC端 WSL/Linux Bash**中，按第 1.3 节设置指向实际工程的 `PROJECT_ROOT`，然后执行：

```bash
python3 -B "$PROJECT_ROOT/tools/package_board.py" --prebuilt \
  --sof "$PROJECT_ROOT/hw/ghrd/output_files/golden_top_hps.sof" \
  --module "$PROJECT_ROOT/dist/cls_classifier64.ko" \
  --app "$PROJECT_ROOT/sw/run_fpga" \
  --model "$PROJECT_ROOT/models/stories15M.bin" \
  --tokenizer "$PROJECT_ROOT/models/tokenizer.bin"
```

当前已有 KO 位于 `dist/cls_classifier64.ko`，因此显式指定该路径；源码构建生成的 KO 位于 `sw/kernel/cls_classifier64.ko`，使用新构建产物时按实际路径替换。

输出位于 `$PROJECT_ROOT/dist/`：`golden_top_hps.sof`、`llama2-agilex5-board.zip` 和 `SHA256SUMS`。按第 2 节部署这套文件。

预编译模式检查文件、AArch64 ELF 头、模块名称与内核 release、模型参数及大小，并记录 SHA256；SOF、KO、应用的兼容性仍须使用已在板端验证的匹配产物。该模式不要求源码构建记录，也不声明已经验证源码来源。正常源码构建使用第 3.5 节的 `package` 目标，它要求 `.build/sof.json`、`.build/ko.json` 和 `.build/app.json` 与当前源码和产物一致。

## 5. 工程目录

```text
hw/ghrd/                 Quartus 工程、RTL、Qsys 系统、IP 和 SPL hex
sw/                      AArch64 应用程序源码
sw/kernel/               cls_classifier64 内核模块源码
tools/build.sh           统一构建入口
tools/download_inputs.py 一键下载并校验工具链、内核归档、模型和 tokenizer
tools/package_board.py   源码构建校验打包、预编译文件打包
tools/run_board.sh       板端条件检查、驱动加载与应用启动
archive/config.gz        纳入版本管理的板端内核配置
run.sh                   运行包中的文本生成入口
models/                  本地模型和 tokenizer 输入
dist/                    生成的交付文件
```

## 6. 常见问题

- **运行后没有文本输出**：将 `2>/dev/null` 改为 `2>"$HOME/llama2-agilex5/run_fpga.stderr"`，再查看该日志。模型上传和初始化发生在 token 输出之前；错误也可能因 stderr 重定向而被隐藏。
- **内核模块不匹配**：在解压后的运行包目录检查 `uname -r` 和 `modinfo "$HOME/llama2-agilex5/sw/kernel/cls_classifier64.ko"`。使用匹配的 BSP 和模块。重命名 KO 不会改变内部模块名或 vermagic。
- **内存不足或启动参数不正确**：检查 `free -m`、`/proc/meminfo` 和 `/proc/cmdline`。运行脚本要求 `MemAvailable` 大于 512 MiB，且恰好一个 `mem=896M` 参数。
- **构建记录缺失或失效**：重新构建受影响的目标，再执行 `bash "$PROJECT_ROOT/tools/build.sh" package`。如果使用的是已有预编译文件，应显式使用 `--prebuilt` 路径。
- **板卡或共享 DDR 被占用、已有驱动加载**：先确认占用进程和驱动状态，再继续操作。
- **请求失败后驱动被保留**：保留 stderr 和 `dmesg`，不要强制卸载驱动或立即发起新请求。重新下载匹配的 HPS SOF，等待 Linux 重新启动后再重试。

## 7. 致谢

软件基于 Andrej Karpathy 的 llama2.c，硬件工程使用 Terasic DE25-Standard 参考设计和 Agilex 5 IP。

## 8. License

BSD 3-Clause License
