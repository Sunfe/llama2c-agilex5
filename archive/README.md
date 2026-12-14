# Kernel Configuration and External Dependencies

`archive/config.gz` is the versioned configuration for board kernel
`6.12.11-g0fd834169474`. The module build imports it when the target kernel
tree has no `.config`; an existing configuration takes precedence.

The compiler and Linux source archives are local build dependencies.
The default dependency directory is this checkout's `archive/`.
Keep downloaded archives and extracted trees out of commits.

On Linux/WSL, the default compiler bin directory is
`archive/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu/bin` from the
checkout root. Both `tools/build.sh` and `tools/build_sw.sh`
use this location. `--toolchain-bin` / `TOOLCHAIN_BIN` can override it.

| Dependency | Version |
| --- | --- |
| Linux-hosted AArch64 compiler | Arm GNU GCC 11.2-2022.02 |
| Windows-hosted AArch64 compiler (MSYS2) | Arm GNU GCC 11.2-2022.02, `mingw-w64-i686` ZIP |
| Linux SoCFPGA source | Commit `0fd8341694741e86e61bd570447d32f23a6d63c9` |
| Board kernel configuration | `config.gz` in this directory |

On native MSYS2, the compiler defaults to
`archive/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu/bin`.
The kernel uses a separate extracted directory ending in `-msys`. Its NTFS
case-sensitive attribute is enabled before extraction so distinct Linux
filenames remain intact. Source archive links are materialized as copies for
Windows compiler access. These steps do not invoke WSL.

From the checkout root:

```bash
bash tools/build.sh prepare
```

Missing archives are downloaded with `curl`, SHA256-checked, and extracted.
Existing usable extracted directories are reused. Download URLs, archive
names, and expected hashes are defined in `tools/prepare_deps.py` and
`tools/toolchain_spec.py`.

Extraction writes directly into the dependency directory, avoiding populated
directory renames that can fail on WSL Windows mounts (`/mnt/c`). An incomplete
marker prevents interrupted extraction from being reused as a complete tree;
rerunning `prepare` re-extracts the verified local archive automatically.
The compiler and kernel archives do not need to be stored in Git or Git LFS.

To choose another dependency directory:

```bash
bash tools/build.sh prepare --deps-dir /path/to/dependency-cache
```

Alternatively, set `LLAMA_DEPS_DIR`. Reuse installed tools with
`--toolchain-bin` / `TOOLCHAIN_BIN` and `--kdir` / `KDIR`; explicit paths
skip downloading the corresponding dependency. For offline preparation,
place the matching archives in the cache before running the command.

See the main README for the complete build and deployment instructions.
