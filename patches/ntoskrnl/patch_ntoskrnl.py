#!/usr/bin/env python3
"""Add the MDL shadow-mapping section and hook four ntoskrnl.exe tail sites.

Assumes the input is wdf-pspcid17-usermode2.Ffqh5z's already-patched
ntoskrnl.exe (all earlier pspcid/SSDT/rundown/CR8/Section/UserMode patches
plus psGetCurrentProcessId included).
"""
import struct
import sys
from elftools.elf.elffile import ELFFile


def align_up(v, a):
    return (v + a - 1) & ~(a - 1)


def make_stub(elf_path, section_name=".text.shadow"):
    with open(elf_path, "rb") as f:
        elf = ELFFile(f)
        sec = elf.get_section_by_name(section_name)
        assert sec is not None and sec["sh_type"] == "SHT_PROGBITS", section_name
        data = bytearray(sec.data())
        rela = elf.get_section_by_name(".rela" + section_name)
        assert rela is not None, "missing relocation section"
        symtab = elf.get_section(rela["sh_link"])
        for r in rela.iter_relocations():
            assert r["r_info_type"] == 2, ("unexpected relocation", r["r_info_type"])
            off = r["r_offset"]
            sym = symtab.get_symbol(r["r_info_sym"])
            value = sym["st_value"] + r["r_addend"] - off
            assert -(1 << 31) <= value < (1 << 31), hex(value)
            struct.pack_into("<i", data, off, value)
        syms = {}
        symtab2 = elf.get_section_by_name(".symtab")
        for s in symtab2.iter_symbols():
            if s.name in ("shadow_map", "shadow_unmap", "shadow_tail_map",
                          "shadow_tail_specify", "shadow_tail_unmap", "shadow_tail_free"):
                syms[s.name] = s["st_value"]
        return bytes(data), syms


def rva_to_off(b, rva):
    pe = struct.unpack_from("<I", b, 0x3c)[0]
    nsec = struct.unpack_from("<H", b, pe + 6)[0]
    optsz = struct.unpack_from("<H", b, pe + 20)[0]
    sh = pe + 24 + optsz
    for i in range(nsec):
        o = sh + i * 40
        vs, va, rs, ro = struct.unpack_from("<IIII", b, o + 8)
        if va <= rva < va + max(vs, rs):
            return ro + (rva - va)
    raise ValueError(hex(rva))


def main(src, dst, elf_path):
    stub, syms = make_stub(elf_path)
    print("stub size %#x symbols %s" % (len(stub), {k: hex(v) for k, v in syms.items()}))

    b = bytearray(open(src, "rb").read())
    pe = struct.unpack_from("<I", b, 0x3c)[0]
    assert b[pe:pe + 4] == b"PE\0\0"
    coff = pe + 4
    nsec = struct.unpack_from("<H", b, coff + 2)[0]
    optsz = struct.unpack_from("<H", b, coff + 16)[0]
    opt = coff + 20
    assert struct.unpack_from("<H", b, opt)[0] == 0x20b
    sec_align = struct.unpack_from("<I", b, opt + 32)[0]
    file_align = struct.unpack_from("<I", b, opt + 36)[0]
    size_of_image = struct.unpack_from("<I", b, opt + 56)[0]
    sh = opt + optsz
    raw_end = 0
    for i in range(nsec):
        o = sh + i * 40
        vs, va, rs, ro = struct.unpack_from("<IIII", b, o + 8)
        raw_end = max(raw_end, ro + rs)
    new_rva = align_up(size_of_image, sec_align)
    new_raw = align_up(max(raw_end, len(b)), file_align)
    raw_size = align_up(len(stub), file_align)
    new_size_of_image = new_rva + align_up(len(stub), sec_align)
    print("new section RVA=%#x raw=%#x rawsize=%#x new SizeOfImage=%#x" %
          (new_rva, new_raw, raw_size, new_size_of_image))
    assert new_rva == 0x67000 and new_raw == 0x98000, (hex(new_rva), hex(new_raw))

    # section header slot must be empty space in the PE header area
    shnew = sh + nsec * 40
    assert not any(b[shnew:shnew + 40]), "section header area is not empty"
    if len(b) < new_raw + raw_size:
        b += b"\0" * (new_raw + raw_size - len(b))
    b[new_raw:new_raw + len(stub)] = stub
    struct.pack_into("<8sIIIIIIHHI", b, shnew, b".shdw\0\0\0", len(stub), new_rva,
                     raw_size, new_raw, 0, 0, 0, 0, 0x60000020)
    struct.pack_into("<H", b, coff + 2, nsec + 1)
    struct.pack_into("<I", b, opt + 56, new_size_of_image)

    # Jump sites: (rva, original first 5 bytes, symbol of new tail)
    sites = [
        (0x197de, b"\x80\x4e\x0a\x01\x8b", "shadow_tail_map"),
        (0x198c3, b"\x80\x4e\x0a\x01\x8b", "shadow_tail_specify"),
        (0x1991c, b"\x80\x66\x0a\xfe\x48", "shadow_tail_unmap"),
        (0x14d67, b"\x65\x48\x8b\x04\x25", "shadow_tail_free"),
    ]
    for site, old, sym in sites:
        off = rva_to_off(b, site)
        got = bytes(b[off:off + 5])
        assert got == old, (hex(site), got.hex(), old.hex())
        target_rva = new_rva + syms[sym]
        disp = target_rva - (site + 5)
        assert -(1 << 31) <= disp < (1 << 31)
        b[off] = 0xe9
        struct.pack_into("<i", b, off + 1, disp)
        print("site %#x -> %s (rva %#x, disp %#x)" % (site, sym, target_rva, disp))

    # recompute the PE checksum
    checksum_off = opt + 0x40
    struct.pack_into("<I", b, checksum_off, 0)
    cks = 0
    for i in range(0, len(b), 2):
        cks += b[i] | ((b[i + 1] << 8) if i + 1 < len(b) else 0)
        cks = (cks & 0xffff) + (cks >> 16)
    cks = (cks & 0xffff) + (cks >> 16)
    cks = (cks + len(b)) & 0xffffffff
    struct.pack_into("<I", b, checksum_off, cks)
    open(dst, "wb").write(b)
    print("wrote %s (%#x bytes), checksum %#x" % (dst, len(b), cks))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2], sys.argv[3])
