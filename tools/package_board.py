#!/usr/bin/env python3
"""Record successful builds and package only the board's runtime inputs."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import sys
import tempfile
import zipfile
from datetime import datetime, timezone

ROOT = Path(__file__).resolve().parent.parent
OUTPUTS = {
    "sof": ("hw/ghrd/output_files/golden_top.sof", "hw/ghrd/output_files/golden_top_hps.sof"),
    "ko": ("sw/kernel/cls_classifier64.ko",),
    "app": ("sw/run_fpga",),
}


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def build_id():
    words = re.findall(r"0x([0-9a-fA-F]{8})U", (ROOT / "sw/build_id.h").read_text())
    if len(words) != 4:
        raise RuntimeError("Invalid sw/build_id.h")
    return "".join(reversed(words)).lower()


def source_hashes(target):
    if target == "sof":
        spec = importlib.util.spec_from_file_location("identity", str(ROOT / "tools/update_gemv_build_id.py"))
        identity = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(identity)
        paths = {ROOT / path for path in identity.HASH_FILES}
        paths.update((ROOT / "hw/ghrd/board_management_ip").glob("*.v"))
        paths.update((ROOT / "hw/ghrd/custom_ip").rglob("*.v"))
        paths.update((ROOT / "hw/ghrd/custom_ip").rglob("*.tcl"))
        paths.update((ROOT / "hw/ghrd/ip/qsys_top").glob("*.ip"))
        for subsystem in ("hps_subsys", "jtag_subsys", "peripheral_subsys"):
            paths.update((ROOT / "hw/ghrd" / subsystem / "ip").rglob("*.ip"))
        paths.update(ROOT / path for path in (
            "hw/ghrd/golden_top.qpf", "hw/ghrd/golden_top_assignment_defaults.qdf",
            "hw/ghrd/software/u-boot/spl/u-boot-spl-dtb.hex", "tools/build_main.sh"))
    elif target == "app":
        paths = set((ROOT / "sw").glob("*.c")) | set((ROOT / "sw").glob("*.h"))
        paths.update(ROOT / path for path in ("sw/Makefile", "tools/build_sw.sh"))
    else:
        paths = {ROOT / "sw/kernel/cls_classifier64.c"}
        paths.update((ROOT / "sw/kernel").glob("*.inc"))
        paths.update(ROOT / path for path in (
            "sw/classifier64.h", "sw/build_id.h", "sw/Makefile", "sw/kernel/Makefile",
            "archive/config.gz", "tools/build_sw.sh"))
    return {path.relative_to(ROOT).as_posix(): digest(path) for path in sorted(paths)}


def check_elf(path):
    with path.open("rb") as source:
        header = source.read(20)
    if len(header) < 20 or header[:6] != b"\x7fELF\x02\x01" or struct.unpack("<H", header[18:20])[0] != 183:
        raise RuntimeError("Expected little-endian ELF64 AArch64: {}".format(path))


def receipt(target):
    outputs = {}
    for relative in OUTPUTS[target]:
        path = ROOT / relative
        if not path.is_file() or not path.stat().st_size:
            raise RuntimeError("Missing build output: {}".format(path))
        if target != "sof":
            check_elf(path)
        outputs[relative] = digest(path)
    return {"build_id": build_id(), "sources": source_hashes(target), "outputs": outputs}


def record(target):
    data = receipt(target)
    data["built_at_utc"] = datetime.now(timezone.utc).isoformat()
    path = ROOT / ".build" / (target + ".json")
    path.parent.mkdir(exist_ok=True)
    path.write_text(json.dumps(data, indent=2) + "\n")
    print("Recorded successful {} build: {}".format(target, path))


def verify():
    data = {}
    for target in OUTPUTS:
        path = ROOT / ".build" / (target + ".json")
        if not path.is_file():
            raise RuntimeError("No successful {} receipt. Run: bash tools/build.sh {}".format(target, target))
        saved = json.loads(path.read_text())
        current = receipt(target)
        if any(saved.get(key) != value for key, value in current.items()):
            raise RuntimeError("{} inputs/output changed since build; rebuild before packaging.".format(target))
        data[target] = saved
    return data


BOARD_README = """Llama2 on Agilex 5 - board runtime

Program the matching dist/golden_top_hps.sof through the host's JTAG first.
Existing BSP prerequisites: AArch64 Linux 6.12.11-g0fd834169474, 4 KiB pages,
exactly one mem=896M, kmod/util-linux and >512 MiB MemAvailable.

From the extracted llama2-agilex5 directory, show generated text only:
sudo bash run.sh -i 'Once upon a time' -n 32 -t 0.8 -p 0.9 -s 17 2>/dev/null

To retain diagnostics without displaying them, replace 2>/dev/null with:
2>run_fpga.stderr
The application flushes decoded token pieces to stdout during generation.
-n is the total position limit, including prompt positions; maximum 256.

Optional integrity check: sha256sum -c SHA256SUMS
On failure preserve stderr/dmesg. Do not force-unload a retained driver.
Recover/reprogram the FPGA before retrying a failed hardware request.
"""


def package(model, tokenizer):
    builds = verify()
    for path in (model, tokenizer):
        if not path.is_file() or not path.stat().st_size:
            raise RuntimeError("Missing/empty runtime input: {}".format(path))
    # This FPGA image has immutable 15M geometry. Reject another checkpoint early.
    with model.open("rb") as source:
        header = source.read(28)
    if (len(header) != 28 or struct.unpack("<7i", header) != (288, 768, 6, 6, 6, 32000, 256)
            or model.stat().st_size != 60816028):
        raise RuntimeError("Model must be the fixed FP32 TinyStories 15M checkpoint (shared classifier).")
    files = {
        "run.sh": (ROOT / "run.sh", 0o755),
        "tools/run_board.sh": (ROOT / "tools/run_board.sh", 0o755),
        "sw/run_fpga": (ROOT / "sw/run_fpga", 0o755),
        "sw/kernel/cls_classifier64.ko": (ROOT / "sw/kernel/cls_classifier64.ko", 0o644),
        "models/stories15M.bin": (model, 0o644),
        "models/tokenizer.bin": (tokenizer, 0o644),
    }
    manifest = {
        "created_at_utc": datetime.now(timezone.utc).isoformat(),
        "build_id": build_id(), "kernel_release": "6.12.11-g0fd834169474",
        "hardware": builds["sof"],
        "files": {name: {"sha256": digest(path), "bytes": path.stat().st_size} for name, (path, _) in files.items()},
        "software_builds": {target: builds[target] for target in ("ko", "app")},
    }
    contents = {name: (path.read_bytes(), mode) for name, (path, mode) in files.items()}
    contents["MANIFEST.json"] = ((json.dumps(manifest, indent=2) + "\n").encode(), 0o644)
    contents["README.txt"] = (BOARD_README.encode(), 0o644)
    sums = "".join("{}  {}\n".format(hashlib.sha256(data).hexdigest(), name) for name, (data, _) in sorted(contents.items()))
    contents["SHA256SUMS"] = (sums.encode(), 0o644)
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    fd, name = tempfile.mkstemp(prefix=".board-", suffix=".zip", dir=str(dist))
    os.close(fd)
    temporary = Path(name)
    try:
        with zipfile.ZipFile(str(temporary), "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as bundle:
            for relative, (data, mode) in sorted(contents.items()):
                info = zipfile.ZipInfo("llama2-agilex5/" + relative)
                info.create_system = 3
                info.external_attr = (stat.S_IFREG | mode) << 16
                info.compress_type = zipfile.ZIP_DEFLATED
                bundle.writestr(info, data)
        with zipfile.ZipFile(str(temporary)) as bundle:
            if bundle.testzip() is not None:
                raise RuntimeError("ZIP integrity check failed")
        shutil.copy2(str(ROOT / OUTPUTS["sof"][1]), str(dist / "golden_top_hps.sof"))
        os.replace(str(temporary), str(dist / "llama2-agilex5-board.zip"))
    finally:
        temporary.unlink(missing_ok=True)
    (dist / "SHA256SUMS").write_text("".join("{}  {}\n".format(digest(dist / path), path) for path in ("llama2-agilex5-board.zip", "golden_top_hps.sof")))
    print("Board ZIP: {}".format(dist / "llama2-agilex5-board.zip"))
    print("Program via host JTAG: {}".format(dist / "golden_top_hps.sof"))
    print("BUILD_ID: {}".format(build_id()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stamp", choices=tuple(OUTPUTS))
    parser.add_argument("--model", type=Path, default=ROOT / "models/stories15M.bin")
    parser.add_argument("--tokenizer", type=Path, default=ROOT / "models/tokenizer.bin")
    args = parser.parse_args()
    if args.stamp:
        record(args.stamp)
    else:
        package(args.model.resolve(), args.tokenizer.resolve())


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        print("Error: {}".format(error), file=sys.stderr)
        sys.exit(1)
