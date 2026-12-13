#!/usr/bin/env python3
"""Prepare external compiler and Linux kernel dependencies."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import posixpath
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent.parent
DEPENDENCIES = {
    "toolchain": {
        "archive": "gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz",
        "directory": "gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu",
        "url": "https://developer.arm.com/-/media/Files/downloads/gnu/11.2-2022.02/binrel/gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz",
        "sha256": "52dbac3eb71dbe0916f60a8c5ab9b7dc9b66b3ce513047baa09fae56234e53f3",
        "required": "bin/aarch64-none-linux-gnu-gcc",
    },
    "kernel": {
        "archive": "linux-socfpga-0fd834169474.tar.gz",
        "directory": "linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9",
        "url": "https://codeload.github.com/altera-fpga/linux-socfpga/tar.gz/0fd8341694741e86e61bd570447d32f23a6d63c9",
        "sha256": "3892f644fec45bb002ee2cc162b7cc05f233f1c1a845d44531caab3ed77f7749",
        "required": "Makefile",
    },
}


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def prepare(cache, name):
    spec = DEPENDENCIES[name]
    archive = cache / spec["archive"]
    destination = cache / spec["directory"]
    marker = destination / ".llama-dependency-sha256"
    if marker.is_file() and marker.read_text().strip() == spec["sha256"] and (destination / spec["required"]).is_file():
        print("Cached {}: {}".format(name, destination), flush=True)
        return
    if destination.exists():
        if (destination / spec["required"]).is_file() and not marker.exists():
            print("Using existing {} directory: {}".format(name, destination), flush=True)
            return
        raise RuntimeError("Incomplete or mismatched directory: {}. Move it aside before retrying.".format(destination))
    if not archive.exists():
        fd, temporary_name = tempfile.mkstemp(prefix=spec["archive"] + ".", suffix=".part", dir=str(cache))
        os.close(fd)
        temporary = Path(temporary_name)
        try:
            if shutil.which("curl") is None:
                raise RuntimeError("curl is required to download {}. Install curl or place {} in the dependency directory.".format(name, spec["archive"]))
            print("Downloading {} with curl: {}".format(name, spec["url"]), flush=True)
            subprocess.run(["curl", "--fail", "--location", "--retry", "3",
                            "--connect-timeout", "30", "--output", str(temporary),
                            spec["url"]], check=True)
            if digest(temporary) != spec["sha256"]:
                raise RuntimeError("Downloaded/local archive SHA256 mismatch: {}".format(spec["archive"]))
            os.replace(str(temporary), str(archive))
        finally:
            temporary.unlink(missing_ok=True)
    with archive.open("rb") as source:
        if source.read(128).startswith(b"version https://git-lfs.github.com/spec/v1"):
            raise RuntimeError("Git LFS pointer found instead of archive data: {}. Replace it with the real archive or remove it so curl can download it.".format(archive))
    if digest(archive) != spec["sha256"]:
        raise RuntimeError("Archive SHA256 mismatch: {}. Move it aside and retry.".format(archive))
    # Validate member paths before letting tar preserve the Linux toolchain's symlinks/modes.
    with tarfile.open(str(archive)) as bundle:
        for member in bundle:
            path = Path(member.name)
            if path.is_absolute() or ".." in path.parts or not path.parts or path.parts[0] != spec["directory"]:
                raise RuntimeError("Unexpected archive member: {}".format(member.name))
            if not (member.isfile() or member.isdir() or member.issym() or member.islnk()):
                raise RuntimeError("Unsupported archive member type: {}".format(member.name))
            if member.issym() or member.islnk():
                target = member.linkname
                if member.issym():
                    target = posixpath.join(posixpath.dirname(member.name), target)
                target = posixpath.normpath(target)
                if not target.startswith(spec["directory"] + "/"):
                    raise RuntimeError("Archive link escapes its directory: {} -> {}".format(member.name, member.linkname))
    with tempfile.TemporaryDirectory(prefix=".extract-", dir=str(cache)) as staging:
        print("Extracting {} (first run only)...".format(name), flush=True)
        subprocess.run(["tar", "-xf", str(archive), "-C", staging], check=True)
        extracted = Path(staging) / spec["directory"]
        if not (extracted / spec["required"]).is_file():
            raise RuntimeError("Expected input missing after extraction: {}".format(spec["required"]))
        (extracted / marker.name).write_text(spec["sha256"] + "\n")
        os.replace(str(extracted), str(destination))
    print("Ready {}: {}".format(name, destination), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", type=Path,
                        default=Path(os.environ.get("LLAMA_DEPS_DIR") or ROOT.parent / "llama2-agilex5-download-cache"))
    parser.add_argument("--component", choices=("all", "toolchain", "kernel"), default="all")
    args = parser.parse_args()
    cache = args.cache_dir.expanduser().resolve()
    if cache == ROOT:
        raise RuntimeError("Use an external dependency directory, not the project root itself.")
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / ".prepare.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        for name in (("kernel", "toolchain") if args.component == "all" else (args.component,)):
            prepare(cache, name)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print("Error: {}".format(error), file=sys.stderr)
        sys.exit(1)
