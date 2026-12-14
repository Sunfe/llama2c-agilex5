#!/usr/bin/env python3
"""Prepare compiler and Linux kernel dependencies (default: archive/)."""
import argparse
try:
    import fcntl
except ImportError:
    fcntl = None
import hashlib
import os
from pathlib import Path
import posixpath
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from toolchain_spec import toolchain_spec, windows_host

ROOT = Path(__file__).resolve().parent.parent
DEPENDENCIES = {
    "toolchain": toolchain_spec(),
    "kernel": {
        "archive": "linux-socfpga-0fd834169474.tar.gz",
        "directory": "linux-socfpga-0fd8341694741e86e61bd570447d32f23a6d63c9",
        "url": "https://codeload.github.com/altera-fpga/linux-socfpga/tar.gz/0fd8341694741e86e61bd570447d32f23a6d63c9",
        "sha256": "3892f644fec45bb002ee2cc162b7cc05f233f1c1a845d44531caab3ed77f7749",
        "required": "Makefile",
        "case_sensitive": True,
    },
}
if windows_host():
    DEPENDENCIES["kernel"]["destination"] = DEPENDENCIES["kernel"]["directory"] + "-msys"


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def validate_member(name, directory):
    path = Path(name)
    if (path.is_absolute() or ".." in path.parts or not path.parts or
            path.parts[0] != directory or "\\" in name or ":" in name):
        raise RuntimeError("Unexpected archive member: {}".format(name))


def ensure_case_sensitive(directory):
    # Test the actual filesystem, not fsutil's localized output/exit status.
    def enabled():
        fd, name = tempfile.mkstemp(prefix=".llamaCase-", dir=str(directory))
        os.close(fd)
        path = Path(name)
        try:
            return not path.with_name(path.name.swapcase()).exists()
        finally:
            path.unlink()
    if enabled():
        return
    windows_path = subprocess.check_output(["cygpath", "-w", str(directory)], text=True).strip()
    fsutil = shutil.which("fsutil.exe")
    if fsutil is None:
        system_root = os.environ.get("SYSTEMROOT", "C:/Windows")
        fsutil = subprocess.check_output(["cygpath", "-u", system_root + "/System32/fsutil.exe"], text=True).strip()
    result = subprocess.run([fsutil, "file", "setCaseSensitiveInfo",
                             windows_path, "enable"], text=True, capture_output=True)
    if not enabled():
        raise RuntimeError("Kernel extraction requires an empty NTFS directory with case sensitivity enabled. "
                           "Use a fresh --cache-dir, or enable the attribute from an elevated Windows shell. "
                           "Directory: {}. {} {}".format(directory, result.stdout.strip(), result.stderr.strip()))
    print("Enabled case-sensitive kernel directory: {}".format(directory), flush=True)


def materialize_links(destination, links):
    pending = list(links)
    while pending:
        deferred = []
        for name, target in pending:
            output = destination.joinpath(*Path(name).parts[1:])
            source = destination.joinpath(*Path(target).parts[1:])
            if not source.exists():
                deferred.append((name, target))
                continue
            output.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, output, dirs_exist_ok=True)
            else:
                shutil.copy2(source, output)
        if len(deferred) == len(pending):
            raise RuntimeError("Unresolved archive links: {}".format(deferred))
        pending = deferred


def prepare(cache, name):
    spec = DEPENDENCIES[name]
    archive = cache / spec["archive"]
    destination = cache / spec.get("destination", spec["directory"])
    marker = destination / ".llama-dependency-sha256"
    incomplete = destination / ".llama-dependency-incomplete"
    resuming = incomplete.is_file()
    if resuming and incomplete.read_text().strip() != spec["sha256"]:
        raise RuntimeError("Interrupted extraction belongs to a different archive: {}. Move it aside before retrying.".format(destination))
    if not resuming and marker.is_file() and marker.read_text().strip() == spec["sha256"] and (destination / spec["required"]).is_file():
        print("Cached {}: {}".format(name, destination), flush=True)
        return
    if destination.exists() and not resuming:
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
    # Validate before extraction, including link targets.
    links = []
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as bundle:
            for member in bundle.infolist():
                validate_member(member.filename, spec["directory"])
                if (member.external_attr >> 16) & 0o170000 == 0o120000:
                    raise RuntimeError("Unexpected ZIP symlink: {}".format(member.filename))
    else:
        with tarfile.open(str(archive)) as bundle:
            for member in bundle:
                validate_member(member.name, spec["directory"])
                if not (member.isfile() or member.isdir() or member.issym() or member.islnk()):
                    raise RuntimeError("Unsupported archive member type: {}".format(member.name))
                if member.issym() or member.islnk():
                    target = member.linkname
                    if member.issym():
                        target = posixpath.join(posixpath.dirname(member.name), target)
                    target = posixpath.normpath(target)
                    if not target.startswith(spec["directory"] + "/"):
                        raise RuntimeError("Archive link escapes its directory: {}".format(member.name))
                    links.append((member.name, target))
    # A populated-directory rename can fail with EACCES on WSL /mnt/c.
    # Extract in place under the cache lock instead. Keep an explicit incomplete
    # marker so an interrupted tar is never mistaken for a usable legacy tree.
    # Retrying re-extracts the same verified archive over the partial contents.
    destination.mkdir(parents=True, exist_ok=True)
    if windows_host() and spec.get("case_sensitive"):
        ensure_case_sensitive(destination)
    incomplete.write_text(spec["sha256"] + "\n")
    print("{} {}...".format("Retrying interrupted extraction of" if resuming else "Extracting", name), flush=True)
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as bundle:
            for member in bundle.infolist():
                relative = Path(member.filename).parts[1:]
                if not relative:
                    continue
                output = destination.joinpath(*relative)
                if member.is_dir():
                    output.mkdir(parents=True, exist_ok=True)
                else:
                    output.parent.mkdir(parents=True, exist_ok=True)
                    with bundle.open(member) as source, output.open("wb") as sink:
                        shutil.copyfileobj(source, sink)
    else:
        command = ["tar", "-xf", str(archive), "-C", str(destination), "--strip-components=1"]
        if windows_host():
            # Native Windows GCC cannot read MSYS emulated symlinks. Defer
            # links until targets exist, then materialize them as real copies.
            command += ["--exclude=" + name for name, _ in links]
        subprocess.run(command, check=True)
        if windows_host():
            materialize_links(destination, links)

    if not (destination / spec["required"]).is_file():
        raise RuntimeError("Expected input missing after extraction: {}".format(spec["required"]))
    marker.write_text(spec["sha256"] + "\n")
    incomplete.unlink()
    print("Ready {}: {}".format(name, destination), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", type=Path,
                        default=Path(os.environ.get("LLAMA_DEPS_DIR") or ROOT / "archive"))
    parser.add_argument("--component", choices=("all", "toolchain", "kernel"), default="all")
    args = parser.parse_args()
    if fcntl is None:
        raise RuntimeError("Run preparation in MSYS2 with /usr/bin/python3 (pacman -S python), or in Linux.")
    cache = args.cache_dir.expanduser().resolve()
    if cache == ROOT:
        raise RuntimeError("Use a dependency subdirectory or external directory, not the project root itself.")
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
