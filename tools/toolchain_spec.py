"""Pinned host-specific Arm GNU toolchains (both target AArch64 Linux)."""
import os
import sys

LINUX_TOOLCHAIN = {
    "archive": "gcc-arm-11.2-2022.02-x86_64-aarch64-none-linux-gnu.tar.xz",
    "sha256": "52dbac3eb71dbe0916f60a8c5ab9b7dc9b66b3ce513047baa09fae56234e53f3",
}
WINDOWS_TOOLCHAIN = {
    "archive": "gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu.zip",
    # Arm GitLab package 4364, file 12681. Its digest differs from the
    # legacy developer.arm.com checksum; keep the URL and digest paired.
    "sha256": "5dc77fe019f9fb2571548129b0ccc1d963a30355c68050929ad5023b98e4117f",
    "url": "https://gitlab.arm.com/api/v4/projects/tooling%2Fgnu-toolchains-for-arm/packages/generic/gnu-toolchain/11.2-2022.02/gcc-arm-11.2-2022.02-mingw-w64-i686-aarch64-none-linux-gnu.zip",
}


def windows_host():
    return os.name == "nt" or sys.platform in ("cygwin", "msys")


def toolchain_spec(host="auto"):
    windows = windows_host() if host == "auto" else host == "msys"
    spec = dict(WINDOWS_TOOLCHAIN if windows else LINUX_TOOLCHAIN)
    spec["directory"] = spec["archive"][:-4] if windows else spec["archive"][:-7]
    spec.setdefault("url", "https://developer.arm.com/-/media/Files/downloads/gnu/11.2-2022.02/binrel/" + spec["archive"])
    spec["required"] = "bin/aarch64-none-linux-gnu-gcc" + (".exe" if windows else "")
    return spec
