#!/usr/bin/env python3
"""Parse Debian .deb (ar archive), extract control/data tarballs. No external tools."""
import os, sys, tarfile, io, struct

DEBS = [
    r"C:/Users/YH/Downloads/byg.iosios.net.hongguofn.helper_2.2.6_iphoneos-arm64.deb",
    r"C:/Users/YH/Downloads/byg.iosios.net.advertisement_3.0_iphoneos-arm64.deb",
    r"C:/Users/YH/Downloads/byg.iosios.net.advertisement.hide_2.3.1_iphoneos-arm64e.deb",
]
OUT_ROOT = r"C:/Users/YH/Downloads/Flex_4/资料/_reverse/extracted"

def parse_ar(path):
    with open(path, "rb") as f:
        data = f.read()
    assert data[:8] == b"!<arch>\n", "not ar"
    pos = 8
    members = []
    while pos + 60 <= len(data):
        hdr = data[pos:pos+60]
        name = hdr[0:16].decode("ascii", "replace").strip()
        size = int(hdr[48:58].decode("ascii").strip())
        fmag = hdr[58:60]
        body = data[pos+60:pos+60+size]
        if name.endswith("/"):
            name = name[:-1]
        members.append((name, body))
        pos += 60 + size
        if pos % 2 == 1:
            pos += 1
    return members

def safe_join(root, name):
    name = name.replace("\\", "/").lstrip("/")
    name = os.path.normpath(name)
    if name.startswith(".."):
        name = name.lstrip(".")
    return os.path.join(root, name)

def main():
    os.makedirs(OUT_ROOT, exist_ok=True)
    for deb in DEBS:
        base = os.path.splitext(os.path.basename(deb))[0]
        out = os.path.join(OUT_ROOT, base)
        os.makedirs(out, exist_ok=True)
        print("=" * 80)
        print("DEB:", base, os.path.getsize(deb), "bytes")
        members = parse_ar(deb)
        for mname, body in members:
            print("  member:", mname, len(body))
        # control
        for mname, body in members:
            if mname.startswith("control"):
                try:
                    tf = tarfile.open(fileobj=io.BytesIO(body), mode="r:*")
                    tf.extractall(out, filter="data")
                except Exception as e:
                    print("   control extract warn:", e)
            if mname.startswith("data"):
                try:
                    tf = tarfile.open(fileobj=io.BytesIO(body), mode="r:*")
                    tf.extractall(out, filter="data")
                except Exception as e:
                    print("   data extract err:", e)
        # list files
        print("  files:")
        for root, dirs, files in os.walk(out):
            for fn in files:
                fp = os.path.join(root, fn)
                rel = os.path.relpath(fp, out)
                print("   ", rel, os.path.getsize(fp))

if __name__ == "__main__":
    main()
