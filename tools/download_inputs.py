#!/usr/bin/env python3
"""Download and SHA256-check the four build inputs; no extraction or build."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from toolchain_spec import toolchain_spec

ROOT = Path(__file__).resolve().parent.parent
INPUTS = (
    ("deps", "gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz",
     "https://developer.arm.com/-/media/Files/downloads/gnu/11.2-2022.02/binrel/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz",
     "52dbac3eb71dbe0916f60a8c5ab9b7dc9b66b3ce513047baa09fae56234e53f3"),
    ("deps", "linux-socfpga-0fd834169474.tar.gz",
     "https://codeload.github.com/altera-fpga/linux-socfpga/tar.gz/0fd8341694741e86e61bd570447d32f23a6d63c9",
     "3892f644fec45bb002ee2cc162b7cc05f233f1c1a845d44531caab3ed77f7749"),
    ("models", "stories15M.bin",
     "https://huggingface.co/karpathy/tinyllamas/resolve/main/stories15M.bin",
     "cd590644d963867a2b6e5a1107f51fad663c41d79c149fbecbbb1f95fa81f49a"),
    ("models", "tokenizer.bin",
     "https://raw.githubusercontent.com/karpathy/llama2.c/350e04fe35433e6d2941dce5a1f53308f87058eb/tokenizer.bin",
     "50a52ef822ee9e83de5ce9d0be0a025a773d019437f58b5ff9dcafb063ece361"),
)


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def download(destination, url, expected_hash):
    if destination.is_file():
        if digest(destination) == expected_hash:
            print("Verified, skipping: {}".format(destination), flush=True)
            return
        print("Checksum mismatch; downloading a replacement: {}".format(destination), flush=True)
    curl = shutil.which("curl")
    if curl is None:
        raise RuntimeError("curl is required to download {}".format(destination.name))
    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix=destination.name + ".", suffix=".part",
                                dir=str(destination.parent))
    os.close(fd)
    temporary = Path(name)
    try:
        print("Downloading: {}".format(destination.name), flush=True)
        subprocess.run([curl, "--fail", "--location", "--retry", "3",
                        "--connect-timeout", "30", "--output", str(temporary), url], check=True)
        if digest(temporary) != expected_hash:
            raise RuntimeError("Downloaded SHA256 mismatch: {}".format(destination.name))
        os.replace(str(temporary), str(destination))
        print("Verified: {}".format(destination), flush=True)
    finally:
        temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--deps-dir", type=Path,
                        default=Path(os.environ.get("LLAMA_DEPS_DIR") or ROOT / "archive"),
                        help="Archive directory (default: LLAMA_DEPS_DIR or project archive/).")
    parser.add_argument("--models-dir", type=Path, default=ROOT / "models",
                        help="Model/tokenizer directory (default: project models/).")
    parser.add_argument("--host", choices=("auto", "linux", "msys"), default="auto",
                        help="Compiler host; auto selects Windows GCC on Windows/MSYS2.")
    args = parser.parse_args()
    directories = {"deps": args.deps_dir.expanduser().resolve(),
                   "models": args.models_dir.expanduser().resolve()}
    failures = []
    compiler = toolchain_spec(args.host)
    inputs = (("deps", compiler["archive"], compiler["url"], compiler["sha256"]),) + INPUTS[1:]
    for group, name, url, expected_hash in inputs:
        try:
            download(directories[group] / name, url, expected_hash)
        except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
            print("Error: {}".format(error), file=sys.stderr, flush=True)
            failures.append(name)
    if failures:
        print("Failed inputs: {}. Fix the cause and rerun; verified files will be skipped."
              .format(", ".join(failures)), file=sys.stderr)
        return 1
    print("All four inputs verified. Archives will be extracted by tools/build.sh.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("Download interrupted; rerun to retry.", file=sys.stderr)
        sys.exit(130)
