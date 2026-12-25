#!/usr/bin/env python3
"""Writes the .DS_Store that arranges the installer window: dmg-layout.py <mounted volume>

Doing this directly, rather than scripting Finder, needs no permissions and works on CI.
"""
import os, plistlib, struct, sys

ICONS = {"Downstream.app": (180, 200), "Applications": (480, 200), ".background": (180, 900)}
BACKGROUND = ".background/background.tiff"
EPOCH = 2082844800  # 1904 to 1970


def alias(volume, relative):
    """A version 2 alias record, which is how Finder stores the background picture."""
    path = os.path.join(volume, relative)
    parent, name, label = os.path.dirname(path), os.path.basename(path), os.path.basename(volume)
    born = lambda p: int(os.stat(p).st_birthtime) + EPOCH
    folder = os.stat(parent).st_ino
    body = struct.pack(">h28pI2shI64pII4s4shhI2s10s", 0, label.encode(), born(volume), b"H+", 5, folder, name.encode(),
                       os.stat(path).st_ino, born(path), b"\0" * 4, b"\0" * 4, -1, -1, 0, b"\0\0", b"\0" * 10)
    wide = lambda s: struct.pack(">H", len(s)) + s.encode("utf-16-be")
    for tag, data in [(0, os.path.basename(parent).encode()), (1, struct.pack(">I", folder)), (14, wide(name)), (15, wide(label)),
                      (18, b"/" + relative.encode()), (19, volume.encode())]:
        body += struct.pack(">HH", tag, len(data)) + data + b"\0" * (len(data) % 2)
    body += struct.pack(">HH", 0xFFFF, 0)
    return struct.pack(">4sHH", b"\0" * 4, len(body) + 8, 2) + body


def records(volume):
    window = {"ContainerShowSidebar": False, "ShowPathbar": False, "ShowSidebar": False, "ShowStatusBar": False, "ShowTabView": False,
              "ShowToolbar": False, "PreviewPaneVisibility": False, "SidebarWidth": 0, "WindowBounds": "{{200, 160}, {660, 428}}"}
    icons = {"arrangeBy": "none", "backgroundColorBlue": 1.0, "backgroundColorGreen": 1.0, "backgroundColorRed": 1.0,
             "backgroundImageAlias": alias(volume, BACKGROUND), "backgroundType": 2, "gridOffsetX": 0.0, "gridOffsetY": 0.0,
             "gridSpacing": 100.0, "iconSize": 112.0, "labelOnBottom": True, "showIconPreview": True, "showItemInfo": False,
             "textSize": 13.0, "viewOptionsVersion": 1}
    blob = lambda b: b"blob" + struct.pack(">I", len(b)) + b
    plist = lambda d: blob(plistlib.dumps(d, fmt=plistlib.FMT_BINARY))
    out = [(".", b"bwsp", plist(window)), (".", b"icvl", b"typeicnv"), (".", b"icvp", plist(icons)), (".", b"vSrn", b"long" + struct.pack(">I", 1))]
    out += [(n, b"Iloc", blob(struct.pack(">II", x, y) + b"\xff" * 6 + b"\0\0")) for n, (x, y) in ICONS.items()]
    return sorted(out, key=lambda r: (r[0].lower(), r[1]))


def ds_store(rows):
    leaf = struct.pack(">II", 0, len(rows)) + b"".join(struct.pack(">I", len(n)) + n.encode("utf-16-be") + code + data for n, code, data in rows)
    assert len(leaf) <= 4096
    # Buddy allocator: block 0 describes the file, block 1 is the header, block 2 the single tree node.
    # Addresses hold the offset with log2(size) in the low five bits.
    header = struct.pack(">IIIII", 2, 0, len(rows), 1, 4096)
    info_at, header_at, leaf_at = 2048, 32, 4096
    addresses = [info_at | 11, header_at | 5, leaf_at | 12]
    free = {n: [] for n in range(32)}
    for n in (6, 7, 8, 9, 10): free[n] = [1 << n]          # 64 ... 2047
    for n in range(13, 31): free[n] = [1 << n]             # 8192 onwards
    info = struct.pack(">II", len(addresses), 0) + b"".join(struct.pack(">I", a) for a in addresses) + b"\0" * 4 * (256 - len(addresses))
    info += struct.pack(">I", 1) + b"\x04DSDB" + struct.pack(">I", 1)
    info += b"".join(struct.pack(">I", len(free[n])) + b"".join(struct.pack(">I", o) for o in free[n]) for n in range(32))
    assert len(info) <= 2048
    data = bytearray(8192)
    data[0:32] = b"Bud1" + struct.pack(">III", info_at, 2048, info_at) + b"\0" * 16
    data[header_at:header_at + len(header)] = header
    data[info_at:info_at + len(info)] = info
    data[leaf_at:leaf_at + len(leaf)] = leaf
    return b"\0\0\0\1" + bytes(data)


if __name__ == "__main__":
    volume = os.path.realpath(sys.argv[1])
    with open(os.path.join(volume, ".DS_Store"), "wb") as f:
        f.write(ds_store(records(volume)))
