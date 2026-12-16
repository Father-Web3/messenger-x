# Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
"""IPA and Mach-O helpers for Father Lab's tweaks. Written for this project; no third-party code.

- rewrite_zip(): writes a new IPA from an old one. Entries that aren't removed or replaced are
  copied byte for byte (their compressed data isn't touched); replaced and added entries are
  deflated fresh.
- remove_dylib() / add_dylib(): remove or add an LC_LOAD_DYLIB / LC_LOAD_WEAK_DYLIB load command
  in a thin arm64 Mach-O.
"""
import struct, time, zlib

# ---------------------------------------------------------------- ZIP

def _eocd(data):
    pos = data.rfind(b"PK\x05\x06", max(0, len(data) - 70000))
    if pos < 0:
        raise ValueError("not a zip file")
    (_, disk, cd_disk, n_here, n_total, cd_size, cd_off, comment_len) = struct.unpack_from("<IHHHHIIH", data, pos)
    if cd_off == 0xFFFFFFFF or n_total == 0xFFFF:
        raise ValueError("ZIP64 archives aren't supported")
    return cd_off, cd_size, n_total


def read_entries(data):
    """Returns entries in central-directory order: dict(name, central, offset, flags, method, crc,
    csize, usize, dostime, dosdate, external)."""
    cd_off, cd_size, count = _eocd(data)
    entries, p = [], cd_off
    for _ in range(count):
        sig, made, need, flags, method, t, d, crc, csize, usize, nlen, xlen, clen, disk, iattr, eattr, off = \
            struct.unpack_from("<IHHHHHHIIIHHHHHII", data, p)
        assert sig == 0x02014B50, "bad central directory"
        if off == 0xFFFFFFFF or csize == 0xFFFFFFFF or usize == 0xFFFFFFFF:
            raise ValueError("ZIP64 entries aren't supported")
        name = data[p + 46:p + 46 + nlen].decode("utf-8")
        size = 46 + nlen + xlen + clen
        entries.append(dict(name=name, central=data[p:p + size], offset=off, flags=flags, method=method,
                            crc=crc, csize=csize, usize=usize, dostime=t, dosdate=d, external=eattr))
        p += size
    # Raw span of each local record: from its header to the next record (covers any data descriptor).
    starts = sorted(e["offset"] for e in entries) + [cd_off]
    nxt = {s: starts[i + 1] for i, s in enumerate(starts[:-1])}
    for e in entries:
        e["span"] = (e["offset"], nxt[e["offset"]])
    return entries


def read_file(data, entry):
    """Uncompressed contents of one entry."""
    off = entry["offset"]
    nlen, xlen = struct.unpack_from("<HH", data, off + 26)
    start = off + 30 + nlen + xlen
    raw = data[start:start + entry["csize"]]
    if entry["method"] == 0:
        return raw
    if entry["method"] == 8:
        return zlib.decompress(raw, -15)
    raise ValueError(f"unsupported compression {entry['method']} for {entry['name']}")


def _dos_now():
    t = time.gmtime()
    return ((t.tm_hour << 11) | (t.tm_min << 5) | (t.tm_sec // 2),
            (((t.tm_year - 1980) << 9) | (t.tm_mon << 5) | t.tm_mday))


def _new_record(name, content, mode, offset, dostime, dosdate):
    nb = name.encode("utf-8")
    if name.endswith("/"):
        method, comp = 0, b""
    else:
        co = zlib.compressobj(9, zlib.DEFLATED, -15)
        comp = co.compress(content) + co.flush()
        method = 8
        if len(comp) >= len(content):
            method, comp = 0, content
    crc = zlib.crc32(content) & 0xFFFFFFFF
    flags = 0x800  # UTF-8 names
    local = struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, flags, method, dostime, dosdate, crc,
                        len(comp), len(content), len(nb), 0) + nb + comp
    external = (mode & 0xFFFF) << 16
    central = struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, (3 << 8) | 20, 20, flags, method, dostime, dosdate,
                          crc, len(comp), len(content), len(nb), 0, 0, 0, 0, external, offset) + nb
    return local, central


def rewrite_zip(src_path, dst_path, remove=(), replace=None, add=None):
    """remove: names or folder prefixes ending in '/' to drop.
    replace: {name: bytes} for existing entries (keeps their date and permissions).
    add: list of (name, bytes, mode) for new entries, written at the end.
    Returns the list of removed names."""
    replace, add = dict(replace or {}), list(add or [])
    data = open(src_path, "rb").read()
    entries = read_entries(data)
    out, central, removed = bytearray(), [], []
    def dropped(name):
        return any(name == r or (r.endswith("/") and name.startswith(r)) for r in remove)
    for e in entries:
        if dropped(e["name"]):
            removed.append(e["name"])
            continue
        if e["name"] in replace:
            mode = (e["external"] >> 16) or 0o100644
            local, cen = _new_record(e["name"], replace.pop(e["name"]), mode, len(out), e["dostime"], e["dosdate"])
            out += local
            central.append(cen)
            continue
        a, b = e["span"]
        cen = bytearray(e["central"])
        struct.pack_into("<I", cen, 42, len(out))
        out += data[a:b]
        central.append(bytes(cen))
    if replace:
        raise KeyError(f"not in the archive: {sorted(replace)}")
    t, d = _dos_now()
    for name, content, mode in add:
        local, cen = _new_record(name, content, mode, len(out), t, d)
        out += local
        central.append(cen)
    cd_off = len(out)
    for c in central:
        out += c
    out += struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, len(central), len(central), len(out) - cd_off, cd_off, 0)
    open(dst_path, "wb").write(out)
    return removed

# ---------------------------------------------------------------- Mach-O

LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB = 0xC, 0x80000018
LC_SEGMENT_64, LC_CODE_SIGNATURE = 0x19, 0x1D


def _header(b):
    magic, cpu, sub, ftype, ncmds, sizeofcmds, flags, _ = struct.unpack_from("<IiiIIIII", b, 0)
    if magic != 0xFEEDFACF:
        raise ValueError("only thin 64-bit Mach-O files are handled")
    return ncmds, sizeofcmds


def _commands(b):
    ncmds, _ = _header(b)
    off = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", b, off)
        yield cmd, off, size
        off += size


def dylib_names(b):
    out = []
    for cmd, off, size in _commands(b):
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
            stroff = struct.unpack_from("<I", b, off + 8)[0]
            out.append(bytes(b[off + stroff:off + size]).split(b"\0")[0].decode())
    return out


def remove_dylib(binary, install_name):
    b = bytearray(binary)
    ncmds, sizeofcmds = _header(b)
    for cmd, off, size in _commands(b):
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
            stroff = struct.unpack_from("<I", b, off + 8)[0]
            if bytes(b[off + stroff:off + size]).split(b"\0")[0].decode() == install_name:
                end = 32 + sizeofcmds
                b[off:end] = b[off + size:end] + b"\0" * size   # close the gap, zero the tail
                struct.pack_into("<II", b, 16, ncmds - 1, sizeofcmds - size)
                return bytes(b)
    raise ValueError(f"{install_name} isn't linked")


def _first_section_offset(b):
    lowest = None
    for cmd, off, size in _commands(b):
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", b, off + 64)[0]
            for i in range(nsects):
                s = off + 72 + 80 * i
                sect_off = struct.unpack_from("<I", b, s + 48)[0]
                sect_size = struct.unpack_from("<Q", b, s + 40)[0]
                if sect_off and sect_size and (lowest is None or sect_off < lowest):
                    lowest = sect_off
    return lowest


def add_dylib(binary, install_name, weak=False):
    """Appends a load command for install_name (current/compat version 1.0)."""
    b = bytearray(binary)
    if install_name in dylib_names(b):
        raise ValueError(f"{install_name} is already linked")
    ncmds, sizeofcmds = _header(b)
    name = install_name.encode() + b"\0"
    size = (24 + len(name) + 7) & ~7
    cmd = struct.pack("<IIIIII", LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB, size, 24, 2, 0x10000, 0x10000)
    cmd = cmd + name + b"\0" * (size - 24 - len(name))
    end = 32 + sizeofcmds
    if end + size > _first_section_offset(b):
        raise ValueError("no room for another load command")
    if any(b[end:end + size]):
        raise ValueError("the space after the load commands isn't empty")
    b[end:end + size] = cmd
    struct.pack_into("<II", b, 16, ncmds + 1, sizeofcmds + size)
    return bytes(b)
