#!/usr/bin/env python3
"""Static Mach-O verifier for Release arm64 iOS binaries.

Guards against the Xcode 26.x Swift `-O -whole-module-optimization` SIL stack-promotion
miscompilation where a local non-escaping closure's `[weak self]` capture is promoted to
a stack slot, initialized with `_swift_weakInit` and immediately destroyed with
`_swift_weakDestroy` before the closure is invoked (leading to LLVM stack slot reuse and
deterministic `EXC_BAD_ACCESS (SIGSEGV)` inside `swift_weakLoadStrong` at runtime).
"""

from __future__ import annotations

import bisect
import struct
import sys
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
LC_SYMTAB = 0x2
LC_DYSYMTAB = 0xB
LC_SEGMENT_64 = 0x19

ARM64_BL_MASK = 0xFC000000
ARM64_BL_OPCODE = 0x94000000


def decode_bl_target(pc: int, insn: int) -> int | None:
    if (insn & ARM64_BL_MASK) != ARM64_BL_OPCODE:
        return None
    imm = insn & 0x03FFFFFF
    if imm & 0x02000000:
        imm -= 0x04000000
    return pc + (imm << 2)


def is_stack_addr_into_x0(insn: int) -> bool:
    # `sub x0, x29, #imm`, `add x0, x29, #imm`, or `add x0, sp, #imm`
    return (insn & 0xFFC003FF) in (0xD10003A0, 0x910003A0, 0x910003E0)


def verify_binary(binary_path: Path) -> int:
    data = binary_path.read_bytes()
    if len(data) < 32:
        print(f"ERROR: {binary_path} is too small to be a Mach-O binary", file=sys.stderr)
        return 2

    magic, cputype, _cpusubtype, _filetype, ncmds, _sizeofcmds, _flags, _reserved = (
        struct.unpack_from("<IIIIIIII", data, 0)
    )
    if magic != MH_MAGIC_64:
        print(f"ERROR: expected 64-bit Mach-O (0x{MH_MAGIC_64:x}), got 0x{magic:x}", file=sys.stderr)
        return 2
    if cputype != 0x0100000C:  # CPU_TYPE_ARM64
        print(f"ERROR: expected ARM64 Mach-O, got cputype=0x{cputype:x}", file=sys.stderr)
        return 2

    off = 32
    text_vmaddr = 0
    stubs_off = 0
    stubs_size = 0
    stubs_res1 = 0
    symoff = nsyms = stroff = 0
    dysym_indoff = 0

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == LC_SEGMENT_64:
            segname = data[off + 8 : off + 24].split(b"\x00", 1)[0].decode("ascii", "replace")
            vmaddr = struct.unpack_from("<Q", data, off + 24)[0]
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            if segname == "__TEXT":
                text_vmaddr = vmaddr
                soff = off + 72
                for _ in range(nsects):
                    sname = data[soff : soff + 16].split(b"\x00", 1)[0].decode("ascii", "replace")
                    saddr, ssize, _sfileoff, _salign, _sreloff, _snreloc, _sflags, sres1, _sres2, _sres3 = (
                        struct.unpack_from("<QQIIIIIIII", data, soff + 32)
                    )
                    if sname == "__stubs":
                        stubs_off = saddr - text_vmaddr
                        stubs_size = ssize
                        stubs_res1 = sres1
                    soff += 80
        elif cmd == LC_SYMTAB:
            symoff, nsyms, stroff, _strsize = struct.unpack_from("<IIII", data, off + 8)
        elif cmd == LC_DYSYMTAB:
            dysym_indoff, _dysym_nind = struct.unpack_from("<II", data, off + 56)
        off += cmdsize

    if stubs_off == 0 or stubs_size == 0 or nsyms == 0:
        print(f"ERROR: could not locate __stubs or LC_SYMTAB in {binary_path}", file=sys.stderr)
        return 2

    # Map stub PCs -> symbol names for weak-reference runtime calls.
    stub_names: dict[int, str] = {}
    for i in range(stubs_size // 12):
        sym_idx = struct.unpack_from("<I", data, dysym_indoff + (stubs_res1 + i) * 4)[0]
        if sym_idx < nsyms:
            n_strx = struct.unpack_from("<I", data, symoff + sym_idx * 16)[0]
            end = data.index(b"\x00", stroff + n_strx)
            name = data[stroff + n_strx : end].decode("utf-8", "replace")
            if "weak" in name.lower():
                stub_names[stubs_off + i * 12] = name

    init_stubs = {pc for pc, name in stub_names.items() if name in ("_swift_weakInit", "_swift_unknownObjectWeakInit")}
    destroy_stubs = {
        pc for pc, name in stub_names.items() if name in ("_swift_weakDestroy", "_swift_unknownObjectWeakDestroy")
    }
    load_stubs = {
        pc
        for pc, name in stub_names.items()
        if name in ("_swift_weakLoadStrong", "_swift_unknownObjectWeakLoadStrong")
    }

    # Build sorted function symbol table for clear diagnostics.
    funcs: list[tuple[int, str]] = []
    for i in range(nsyms):
        n_strx, n_type, n_sect, _n_desc, n_value = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
        if n_sect == 1 and text_vmaddr <= n_value < text_vmaddr + stubs_off and (n_type & 0xE0) == 0:
            end = data.index(b"\x00", stroff + n_strx)
            name = data[stroff + n_strx : end].decode("utf-8", "replace")
            funcs.append((n_value - text_vmaddr, name))
    funcs.sort()
    func_addrs = [a for a, _ in funcs]

    def func_for(pc: int) -> tuple[int, str]:
        idx = bisect.bisect_right(func_addrs, pc) - 1
        if idx >= 0:
            return funcs[idx]
        return (0, f"<unknown@0x{pc:x}>")

    issues: list[str] = []
    stack_inits_by_func: dict[int, list[tuple[int, str]]] = {}
    destroys_by_func: dict[int, list[tuple[int, str]]] = {}
    loads_by_func: dict[int, list[int]] = {}
    total_weak_inits = 0

    for pc in range(0x4000, stubs_off, 4):
        insn = struct.unpack_from("<I", data, pc)[0]
        target = decode_bl_target(pc, insn)
        if target is None:
            continue

        if target in init_stubs:
            total_weak_inits += 1
            faddr, fname = func_for(pc)
            # Check 1: immediate weakInit -> weakDestroy within 16 bytes (zero intervening work).
            for delta in (4, 8, 12, 16):
                if pc + delta >= stubs_off:
                    break
                next_target = decode_bl_target(pc + delta, struct.unpack_from("<I", data, pc + delta)[0])
                if next_target in destroy_stubs:
                    issues.append(
                        f"Immediate {stub_names[target]} -> {stub_names[next_target]} (delta={delta}B) "
                        f"at {fname}+0x{pc - faddr:x} (file 0x{pc:x})"
                    )
                    break

            # Check 2: stack-promoted weakInit without any weakLoadStrong in the same function.
            if any(
                pc >= back and is_stack_addr_into_x0(struct.unpack_from("<I", data, pc - back)[0])
                for back in (4, 8, 12, 16)
            ):
                stack_inits_by_func.setdefault(faddr, []).append((pc, stub_names[target]))
        elif target in destroy_stubs:
            faddr, _ = func_for(pc)
            destroys_by_func.setdefault(faddr, []).append((pc, stub_names[target]))
        elif target in load_stubs:
            faddr, _ = func_for(pc)
            loads_by_func.setdefault(faddr, []).append(pc)

    for faddr, inits in sorted(stack_inits_by_func.items()):
        if faddr in destroys_by_func and faddr not in loads_by_func:
            _, fname = func_for(faddr)
            issues.append(
                f"Stack-promoted weakInit + weakDestroy without local weakLoadStrong in {fname}: "
                f"inits={[hex(p - faddr) for p, _ in inits]}, "
                f"destroys={[hex(p - faddr) for p, _ in destroys_by_func[faddr]]}"
            )

    if issues:
        print(f"FAIL: detected {len(issues)} Swift Release weak-capture miscompilation issue(s) in {binary_path}:", file=sys.stderr)
        for item in issues:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print(
        f"PASS: verified {binary_path.name} ({len(data)} bytes, {total_weak_inits} weakInit sites, "
        f"0 premature stack-promoted weakDestroy miscompilations)"
    )
    return 0


def main() -> int:
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <path/to/OrbitMobile>", file=sys.stderr)
        return 2
    return verify_binary(Path(sys.argv[1]))


if __name__ == "__main__":
    raise SystemExit(main())
