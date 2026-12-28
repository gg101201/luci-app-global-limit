#!/usr/bin/env python3
"""Build a reproducible OpenWrt/ImmortalWrt opkg (.ipk) package without the OpenWrt SDK."""

import gzip
import hashlib
import io
import os
import pathlib
import subprocess
import tarfile

PKG_NAME = "luci-app-global-limit"
PKG_VERSION = "1.3.0-1"
PKG_ARCH = "all"
OUTPUT_NAME = f"{PKG_NAME}_{PKG_VERSION}_{PKG_ARCH}.ipk"

BASE_DIR = pathlib.Path(__file__).resolve().parent
DIST_DIR = BASE_DIR / "dist"


def get_reproducible_mtime() -> int:
    env_epoch = os.environ.get("SOURCE_DATE_EPOCH")
    if env_epoch and env_epoch.isdigit():
        return int(env_epoch)
    try:
        out = subprocess.check_output(
            ["git", "-C", str(BASE_DIR), "log", "-1", "--format=%ct"],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
        if out.isdigit():
            return int(out)
    except Exception:
        pass
    return 1735000000


MTIME = get_reproducible_mtime()

# (source_relative_path, target_path_in_ipk, mode)
DATA_FILES = [
    ("root/etc/config/global_limit", "etc/config/global_limit", 0o644),
    ("root/etc/init.d/global_limit", "etc/init.d/global_limit", 0o755),
    ("root/etc/hotplug.d/iface/95-global_limit", "etc/hotplug.d/iface/95-global_limit", 0o755),
    ("root/etc/uci-defaults/99-global_limit", "etc/uci-defaults/99-global_limit", 0o755),
    ("root/usr/libexec/global-limit/core.sh", "usr/libexec/global-limit/core.sh", 0o755),
    ("luasrc/controller/global_limit.lua", "usr/lib/lua/luci/controller/global_limit.lua", 0o644),
    ("luasrc/model/cbi/global_limit.lua", "usr/lib/lua/luci/model/cbi/global_limit.lua", 0o644),
    ("luasrc/view/global_limit/status.htm", "usr/lib/lua/luci/view/global_limit/status.htm", 0o644),
]

CONFFILES = "/etc/config/global_limit\n"

POSTINST = """#!/bin/sh
[ -n "${IPKG_INSTROOT}" ] && exit 0
if [ -f /etc/uci-defaults/99-global_limit ]; then
	sh /etc/uci-defaults/99-global_limit
fi
if [ -x /etc/init.d/global_limit ]; then
	/etc/init.d/global_limit enable >/dev/null 2>&1 || true
	/etc/init.d/global_limit restart >/dev/null 2>&1 || true
fi
rm -rf /tmp/luci-indexcache /tmp/luci-modulecache/ 2>/dev/null || true
if [ -x /usr/libexec/global-limit/core.sh ]; then
	echo "luci-app-global-limit installed. Dependency check:"
	/usr/libexec/global-limit/core.sh check || true
fi
exit 0
"""

PRERM = """#!/bin/sh
[ -n "${IPKG_INSTROOT}" ] && exit 0
if [ -x /usr/libexec/global-limit/core.sh ]; then
	/usr/libexec/global-limit/core.sh stop >/dev/null 2>&1 || true
fi
if [ "${1:-remove}" = "remove" ] && [ -x /etc/init.d/global_limit ]; then
	/etc/init.d/global_limit disable >/dev/null 2>&1 || true
fi
exit 0
"""

POSTRM = """#!/bin/sh
[ -n "${IPKG_INSTROOT}" ] && exit 0
if [ "${1:-remove}" = "remove" ]; then
	uci -q batch <<-EOF >/dev/null 2>&1
		delete ucitrack.@global_limit[-1]
		commit ucitrack
	EOF
	if [ -f /etc/crontabs/root ] && grep -q '#global-limit-sched' /etc/crontabs/root 2>/dev/null; then
		grep -v '#global-limit-sched' /etc/crontabs/root > /tmp/gl_cron.tmp 2>/dev/null || true
		mv /tmp/gl_cron.tmp /etc/crontabs/root
		/etc/init.d/cron restart >/dev/null 2>&1 || true
	fi
fi
rm -rf /tmp/luci-indexcache /tmp/luci-modulecache/ 2>/dev/null || true
exit 0
"""


def make_tar_gz(entries):
    """Create a deterministic POSIX ustar tar.gz in memory."""
    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, mtime=MTIME) as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.USTAR_FORMAT) as tf:
            for arcname, data, mode in entries:
                info = tarfile.TarInfo(name=arcname)
                info.uid = 0
                info.gid = 0
                info.uname = "root"
                info.gname = "root"
                info.mtime = MTIME
                info.mode = mode
                if data is None:
                    info.type = tarfile.DIRTYPE
                    info.size = 0
                    tf.addfile(info)
                else:
                    info.type = tarfile.REGTYPE
                    info.size = len(data)
                    tf.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def collect_dirs(file_paths):
    dirs = set()
    for path in file_paths:
        parts = path.split("/")
        for i in range(1, len(parts)):
            dirs.add("/".join(parts[:i]))
    return sorted(dirs)


def build_ipk():
    # 1. Build data.tar.gz
    data_entries = [("./", None, 0o755)]
    target_paths = [t for _, t, _ in DATA_FILES]
    for d in collect_dirs(target_paths):
        data_entries.append((f"./{d}/", None, 0o755))

    installed_size = 0
    for src_rel, dst_rel, mode in DATA_FILES:
        src = BASE_DIR / src_rel
        data = src.read_bytes()
        if b"\r" in data:
            raise ValueError(f"CRLF line ending found in {src_rel}")
        installed_size += len(data)
        data_entries.append((f"./{dst_rel}", data, mode))

    data_tar_gz = make_tar_gz(data_entries)

    # 2. Build control.tar.gz
    control_text = (
        f"Package: {PKG_NAME}\n"
        f"Version: {PKG_VERSION}\n"
        "Depends: libc\n"
        f"Source: package/{PKG_NAME}\n"
        f"SourceName: {PKG_NAME}\n"
        "License: MIT\n"
        "Section: luci\n"
        f"Architecture: {PKG_ARCH}\n"
        f"Installed-Size: {installed_size}\n"
        "Description: Per-IP and global bandwidth limiter for OpenWrt/ImmortalWrt 21.02 (fw3 + tc + IFB), with 2-tier total cap, IP/MAC rules, schedule, IPv6 cap, live per-IP speed monitor, and MTK HWNAT runtime pause support.\n"
    )

    control_entries = [
        ("./", None, 0o755),
        ("./control", control_text.encode("utf-8"), 0o644),
        ("./conffiles", CONFFILES.encode("utf-8"), 0o644),
        ("./postinst", POSTINST.encode("utf-8"), 0o755),
        ("./prerm", PRERM.encode("utf-8"), 0o755),
        ("./postrm", POSTRM.encode("utf-8"), 0o755),
    ]
    control_tar_gz = make_tar_gz(control_entries)

    # 3. Build outer .ipk (OpenWrt opkg tar.gz format)
    debian_binary = b"2.0\n"
    outer_entries = [
        ("./debian-binary", debian_binary, 0o644),
        ("./control.tar.gz", control_tar_gz, 0o644),
        ("./data.tar.gz", data_tar_gz, 0o644),
    ]
    ipk_bytes = make_tar_gz(outer_entries)

    DIST_DIR.mkdir(parents=True, exist_ok=True)
    out_path = DIST_DIR / OUTPUT_NAME
    out_path.write_bytes(ipk_bytes)

    sha256 = hashlib.sha256(ipk_bytes).hexdigest()
    print(f"Built: {out_path}")
    print(f"Size:  {len(ipk_bytes)} bytes (Installed-Size: {installed_size} bytes)")
    print(f"MTIME: {MTIME}")
    print(f"SHA256: {sha256}")


if __name__ == "__main__":
    build_ipk()
