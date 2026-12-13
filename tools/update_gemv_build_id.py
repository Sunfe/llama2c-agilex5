#!/usr/bin/env python3
"""
Synchronize a deterministic GEMV hardware BUILD_ID.

Usage:
    python3 tools/update_gemv_build_id.py
    python3 tools/update_gemv_build_id.py --check

Python 3.8+, standard library only.

The BUILD_ID is the first 128 bits of SHA256 over selected
hardware source/config files, with the RTL BUILD_ID zeroed.

This script does not build or program the FPGA.
"""

import argparse
import hashlib
import os
from pathlib import Path
import re
import stat
import sys
import tempfile


# Locate the project from this script's location.
ROOT = Path(__file__).resolve().parent.parent

RTL = "hw/ghrd/ip/gemv_var_fp32/gemv_var_fp32.sv"
PROBE_RTL = "hw/ghrd/ip/cls_bw_probe/cls_bw_probe.sv"
PROBE_HEADER = "sw/build_id.h"

# Deliberately selected hardware inputs.
# Do not add logs, backups, SOF files or generated build reports.
HASH_FILES = (
    RTL,
    PROBE_RTL,
    "hw/ghrd/ip/cls_bw_probe/cls_bw_probe_hw.tcl",
    "hw/ghrd/ip/cls_bw_probe/cls_probe_reset.sv",
    "hw/ghrd/ip/qsys_top/cls_bw_probe_0.ip",
    "hw/ghrd/ip/qsys_top/clk_200.ip",
    "hw/ghrd/ip/qsys_top/rst_200.ip",
    "hw/ghrd/ip/qsys_top/qsys_top_probe_reset_ctrl_0.ip",
    "hw/ghrd/ip/qsys_top/clk_100.ip",
    "hw/ghrd/ip/qsys_top/rst_in.ip",
    "hw/ghrd/hps_subsys/hps_subsys.qsys",
    "hw/ghrd/peripheral_subsys/peripheral_subsys.qsys",
    "hw/ghrd/jtag_subsys/jtag_subsys.qsys",
    "hw/ghrd/hps_subsys/ip/hps_subsys/agilex_hps.ip",
    "hw/ghrd/hps_subsys/ip/hps_subsys/f2sdram_adapter.ip",
    "hw/ghrd/custom_ip/f2sdram_adapter/f2sdram_adapter_hw.tcl",
    "hw/ghrd/ip/gemv_var_fp32/att_arithmetic.sv",
    "hw/ghrd/ip/gemv_var_fp32/att_fp32_div.sv",
    "hw/ghrd/ip/gemv_var_fp32/att_expf_seq.sv",
    "hw/ghrd/ip/gemv_var_fp32/smp_engine.sv",
    "hw/ghrd/ip/gemv_var_fp32/smp_state_store.sv",
    "hw/ghrd/ip/gemv_var_fp32/profile_state_store.sv",
    "hw/ghrd/ip/gemv_var_fp32/smp_rom.sv",
    "tools/generate_smp_rom.py",
    "tools/generate_ctrl_program.py",
    "tools/configure_ctrl.tcl",
    "hw/ghrd/ip/gemv_4x4_test/gemv_4x4_test.sv",
    "hw/ghrd/ip/gemv_4x4_test/gemv_4x4_test_hw.tcl",
    "hw/ghrd/ip/fp32_board_test/fp32_board_test.sv",
    "hw/ghrd/ip/fp32_board_test/fp32_board_test_hw.tcl",
    "hw/ghrd/ip/qsys_top/qsys_top_gemv_4x4_test_1.ip",
    "hw/ghrd/ip/qsys_top/qsys_top_fp32_board_test_0.ip",
    "hw/ghrd/ip/gemv_var_fp32/ctrl_control.sv",
    "hw/ghrd/ip/gemv_var_fp32/att_compute.sv",
    "hw/ghrd/ip/gemv_var_fp32/att_memory.sv",
    "hw/ghrd/ip/gemv_var_fp32/rms_fp32_sqrt.sv",
    "hw/ghrd/ip/gemv_var_fp32/rms_arithmetic_service.sv",
    "hw/ghrd/ip/gemv_var_fp32/rms_compute.sv",
    "hw/ghrd/ip/gemv_var_fp32/rms_registers.sv",
    "hw/ghrd/ip/gemv_var_fp32/gemv_var_fp32_hw.tcl",
    "hw/ghrd/ip/fp32_board_test/fp32_serial.sv",
    "hw/ghrd/ip/gemv_fp32_mul_ip.ip",
    "hw/ghrd/ip/gemv_fp32_add_ip.ip",
    "hw/ghrd/ip/pll.ip",
    "hw/ghrd/qsys_top.qsys",
    "hw/ghrd/ip/qsys_top/qsys_top_gemv_var_fp32_0.ip",
    "hw/ghrd/golden_top.v",
    "hw/ghrd/golden_top.qsf",
    "hw/ghrd/ghrd_timing.sdc",
    "hw/ghrd/jtag.sdc",
)

RTL_ID = re.compile(
    r"(\blocalparam\s+logic\s*\[\s*127\s*:\s*0\s*\]"
    r"\s+BUILD_ID\s*=\s*128'h)"
    r"([0-9a-fA-F_]+)"
    r"(\s*;)"
)

def fail(message):
    raise RuntimeError(message)


def exactly_one(pattern, text, label):
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        fail("{}: expected one match, found {}".format(label, len(matches)))
    return matches[0]


def decode_source(raw, label):
    # Preserve the original LF/CRLF style when writing.
    if b"\r" in raw.replace(b"\r\n", b""):
        fail("{}: unsupported bare CR".format(label))

    crlf = b"\r\n" in raw
    if crlf and b"\n" in raw.replace(b"\r\n", b""):
        fail("{}: mixed LF/CRLF line endings".format(label))

    newline = "\r\n" if crlf else "\n"
    text = raw.decode("utf-8").replace("\r\n", "\n")
    return text, newline


def encode_source(text, newline):
    return text.replace("\n", newline).encode("utf-8")


def set_rtl_id(text, build_id):
    match = exactly_one(RTL_ID, text, "RTL BUILD_ID")
    old_id = match.group(2).replace("_", "")
    if len(old_id) != 32:
        fail("Installed RTL BUILD_ID must contain 128 bits")

    return (
        text[:match.start(2)]
        + build_id
        + text[match.end(2):]
    )


def atomic_write(path, raw, mode):
    fd, name = tempfile.mkstemp(
        prefix=path.name + ".",
        suffix=".tmp",
        dir=str(path.parent),
    )
    temporary = Path(name)
    try:
        with os.fdopen(fd, "wb") as out:
            out.write(raw)
            out.flush()
            os.fsync(out.fileno())
        os.chmod(temporary, mode)
        os.replace(str(temporary), str(path))
    finally:
        if temporary.exists():
            temporary.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check",
        action="store_true",
        help="check synchronization without modifying files",
    )
    args = parser.parse_args()

    snapshots = {}

    def read(relative):
        path = ROOT / relative
        if not path.is_file() or path.is_symlink():
            fail("Expected a regular file: {}".format(path))
        if relative not in snapshots:
            snapshots[relative] = path.read_bytes()
        return snapshots[relative]

    rtl_text, rtl_newline = decode_source(read(RTL), RTL)
    probe_text, probe_newline = decode_source(read(PROBE_RTL), PROBE_RTL)
    header_text, header_newline = decode_source(read(PROBE_HEADER), PROBE_HEADER)

    old_rtl_match = exactly_one(RTL_ID, rtl_text, "RTL BUILD_ID")
    old_rtl_id = old_rtl_match.group(2).replace("_", "").lower()

    # Correct the old UUID/manifest comment if it is present.
    canonical_rtl = rtl_text.replace(
        "Opaque build token; source hashes are in the manifest.",
        "BUILD_ID: SHA-256 prefix of selected hardware sources/config.",
    )

    # Exclude the generated ID value from its own hash.
    canonical_rtl = set_rtl_id(canonical_rtl, "0" * 32)

    hasher = hashlib.sha256()
    hasher.update(b"GEMV_CLS1_PROBE_SELECTED_HW_SHA256_V2\0")

    for relative in HASH_FILES:
        if relative == RTL:
            content = canonical_rtl.encode("utf-8")
        elif relative == PROBE_RTL:
            content = set_rtl_id(probe_text, "0" * 32).encode("utf-8")
        else:
            # Normalize CRLF for stable IDs across Git line-ending conversion.
            content = read(relative).replace(b"\r\n", b"\n")

        name = relative.encode("utf-8")

        # Include filenames and explicit lengths to frame each input.
        hasher.update(len(name).to_bytes(4, "big"))
        hasher.update(name)
        hasher.update(len(content).to_bytes(8, "big"))
        hasher.update(content)

    full_hash = hasher.hexdigest()
    build_id = full_hash[:32]

    new_rtl_text = set_rtl_id(canonical_rtl, build_id)
    value = int(build_id, 16)
    words = [(value >> (32 * index)) & 0xFFFFFFFF for index in range(4)]

    changes = []
    new_probe_text = set_rtl_id(probe_text, build_id)
    header_pattern = re.compile(r"(#define BP_BUILD_WORDS )\{[^\n]*\}")
    header_match = exactly_one(header_pattern, header_text, "shared software BUILD_ID")
    old_words = re.findall(r"0x([0-9a-fA-F]{1,8})U", header_match.group(0))
    if len(old_words) != 4:
        fail("BP_BUILD_WORDS must contain four hexadecimal uint32 words")
    old_header_id = "".join("{:08x}".format(int(word, 16)) for word in reversed(old_words))
    new_header_text = header_pattern.sub(
        lambda m: m[1] + "{" + ",".join("0x{:08x}U".format(word) for word in words) + "}",
        header_text,
    )
    for relative, new_raw in (
        (RTL, encode_source(new_rtl_text, rtl_newline)),
        (PROBE_RTL, encode_source(new_probe_text, probe_newline)),
        (PROBE_HEADER, encode_source(new_header_text, header_newline)),
    ):
        if new_raw != snapshots[relative]:
            path = ROOT / relative
            changes.append({
                "path": path,
                "old": snapshots[relative],
                "new": new_raw,
                "mode": stat.S_IMODE(path.stat().st_mode),
            })

    print("Project root :", ROOT)
    print("Input files  :", len(HASH_FILES))
    print("SHA256       :", full_hash)
    print("BUILD_ID     :", build_id)
    print("RTL old ID   :", old_rtl_id)
    print("Software ID :", old_header_id)

    for index, word in enumerate(words):
        print(
            "expected_id[{}] = UINT32_C(0x{:08x})".format(index, word)
        )

    # Check that inputs have not changed while preparing the patch.
    for relative, raw in snapshots.items():
        if (ROOT / relative).read_bytes() != raw:
            fail("Input changed during execution: " + relative)

    if args.check:
        if changes:
            fail(
                "BUILD_ID fields or generated identity text need updating. "
                "Run this script without --check."
            )
        print("PASS: RTL and shared software header match the selected hardware inputs.")
        return

    if not changes:
        print("UNCHANGED: IDs are already synchronized; no files written.")
        return

    # Prepare all backups before changing source files.
    for item in changes:
        suffix = hashlib.sha256(item["old"]).hexdigest()[:16]
        backup = Path(str(item["path"]) + ".before_build_id." + suffix)
        if backup.exists():
            if backup.read_bytes() != item["old"]:
                fail("Existing backup has unexpected contents: " + str(backup))
        else:
            with backup.open("xb") as out:
                out.write(item["old"])
        print("Backup:", backup)

    applied = []
    try:
        for item in changes:
            if item["path"].read_bytes() != item["old"]:
                fail("Source changed before write: " + str(item["path"]))
            atomic_write(item["path"], item["new"], item["mode"])
            applied.append(item)

    except BaseException:
        for item in reversed(applied):
            try:
                if item["path"].read_bytes() != item["new"]:
                    fail("File changed after write; refusing to overwrite it")
                atomic_write(item["path"], item["old"], item["mode"])
            except Exception as recovery_error:
                print(
                    "Rollback failed for {}: {}".format(
                        item["path"], recovery_error
                    ),
                    file=sys.stderr,
                )
        raise

    for item in changes:
        print("Updated:", item["path"])

    print("DONE: rebuild the FPGA image, application and kernel module.")
    print("Expected board BUILD_ID:", build_id)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, UnicodeError) as exc:
        print("ERROR:", exc, file=sys.stderr)
        sys.exit(1)
