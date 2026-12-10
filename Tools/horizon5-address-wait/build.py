"""Generate the Horizon 5 address-wait patch for the exact Wine build Cell supports."""

from base64 import b64encode
from hashlib import sha256
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "Tools/pe"))
from pebuild import align, parse

if len(sys.argv) != 2:
    raise SystemExit("Usage: build.py /path/to/pinned/Wine/wine")
original = Path(sys.argv[1]) / "lib/wine/x86_64-windows/ntdll.dll"
module = bytearray(original.read_bytes())
assert sha256(module).hexdigest() == "568eb83a945ceb7eedbb7a095bb52aa82d29eca0ffc062109151699043b29aa0"

pe = struct.unpack_from("<I", module, 0x3c)[0]
coff = pe + 4
optional = coff + 20
count = struct.unpack_from("<H", module, coff + 2)[0]
section_table = optional + struct.unpack_from("<H", module, coff + 16)[0]
page, block = struct.unpack_from("<II", module, optional + 32)
text_rva = struct.unpack_from("<I", module, optional + 56)[0]
header_limit = struct.unpack_from("<I", module, optional + 60)[0]
assert section_table + (count + 2) * 40 < header_limit

def file_offset(rva):
    for index in range(count):
        size, start, raw_size, raw_start = struct.unpack_from("<IIII", module, section_table + index * 40 + 8)
        if start <= rva < start + max(size, raw_size):
            return raw_start + rva - start
    raise ValueError(f"Unmapped RVA {rva:#x}")

exception_directory = optional + 112 + 3 * 8
old_unwind_rva, old_unwind_size = struct.unpack_from("<II", module, exception_directory)
old_unwind_offset = file_offset(old_unwind_rva)
old_unwind = module[old_unwind_offset:old_unwind_offset + old_unwind_size]

with tempfile.TemporaryDirectory() as folder:
    obj = Path(folder) / "address_wait.obj"
    subprocess.run(["clang", "-target", "x86_64-pc-windows-msvc", "-O2", "-c", "-ffreestanding", "-fno-builtin",
                    "-fno-stack-protector", "-mno-stack-arg-probe", "-funwind-tables", "-fasynchronous-unwind-tables",
                    "-Wall", "-Werror", str(Path(__file__).with_name("address_wait.c")), "-o", str(obj)], check=True)
    sections, symbols = parse(obj.read_bytes())
text = bytearray()
sections_by_name = {}
for section in sections:
    if section["name"] not in {".text", ".rdata", ".pdata", ".xdata"}:
        continue
    text.extend(bytes(align(len(text), section["align"]) - len(text)))
    section["output"] = len(text)
    section["rva"] = text_rva + len(text)
    sections_by_name[section["name"]] = section
    text.extend(section["data"])

unwind_rva = text_rva + align(len(text), 4)
unwind = sections_by_name.get(".pdata")
unwind_size = len(old_unwind) + (unwind["size"] if unwind else 0)
data_rva = align(unwind_rva + unwind_size, page)
data = next(section for section in sections if section["name"] == ".bss")
data["rva"] = data_rva
imports = {"NtWaitForAlertByThreadId": 0x10960, "NtAlertThreadByThreadId": 0xf660, "RtlVirtualUnwind2": 0x3b1a0}

def symbol_rva(symbol):
    if symbol["section"] == 0:
        return imports[symbol["name"]]
    return sections[symbol["section"] - 1]["rva"] + symbol["value"]

for section in sections_by_name.values():
    for offset, index, kind in section["relocs"]:
        location = section["output"] + offset
        addend = struct.unpack_from("<i", text, location)[0]
        target = symbol_rva(symbols[index]) + addend
        if kind == 3:
            struct.pack_into("<I", text, location, target)
        else:
            assert 4 <= kind <= 9
            struct.pack_into("<i", text, location, target - (text_rva + location + kind))

text.extend(bytes(unwind_rva - text_rva - len(text)))
text.extend(old_unwind)
if unwind:
    text.extend(text[unwind["output"]:unwind["output"] + unwind["size"]])
    struct.pack_into("<II", module, exception_directory, unwind_rva, unwind_size)

new_section = align(len(module), block)
raw_size = align(len(text), block)
struct.pack_into("<8sIIIIIIHHI", module, section_table + 40 * count,
                 b".cwtext", len(text), text_rva, raw_size, new_section, 0, 0, 0, 0, 0x60000020)
struct.pack_into("<8sIIIIIIHHI", module, section_table + 40 * (count + 1),
                 b".cwbss", data["size"], data_rva, 0, 0, 0, 0, 0, 0, 0xc0000080)
struct.pack_into("<H", module, coff + 2, count + 2)
struct.pack_into("<I", module, optional + 56, align(data_rva + data["size"], page))
module.extend(bytes(new_section - len(module)))
module.extend(text)
module.extend(bytes(raw_size - len(text)))

for name, rva in {"cell_virtual_unwind": 0x3b100, "cell_wait": 0x3c400, "cell_wake_all": 0x3c660, "cell_wake_one": 0x3c820}.items():
    next_symbol = next(symbol for symbol in symbols if symbol and symbol["name"] == name)
    offset = file_offset(rva)
    module[offset:offset + 5] = b"\xe9" + struct.pack("<i", symbol_rva(next_symbol) - (rva + 5))

# Guard RtlVirtualUnwind2's leaf-function path against NULL HandlerData pointers.
leaf_unwind_offset = file_offset(0x3be01)
assert bytes(module[leaf_unwind_offset:leaf_unwind_offset + 30]) == bytes.fromhex(
    "488b8424e000000048c70000000000488b84240801000048c70000000000"
)
module[leaf_unwind_offset:leaf_unwind_offset + 30] = bytes.fromhex(
    "488b8424e00000004885c0740448832000488b8424080100004883200090"
)

before = original.read_bytes()
edits = []
for offset, (old, new) in enumerate(zip(before, module)):
    if old == new:
        continue
    if edits and offset - edits[-1][-1] < 4:
        edits[-1].append(offset)
    else:
        edits.append([offset])
edits_text = []
for offsets in edits:
    start, end = offsets[0], offsets[-1] + 1
    encoded = ", ".join(f"0x{byte:02x}" for byte in module[start:end])
    edits_text.append(f"        (0x{start:x}, [{encoded}])")

code_size = unwind_rva - text_rva
code = b64encode(text[:code_size]).decode()
unwind_tail = b64encode(text[code_size + len(old_unwind):]).decode()
lines = "\n".join("    " + code[index:index + 100] for index in range(0, len(code), 100))
rows = ",\n".join(edits_text)
swift = f'''// Generated by Tools/horizon5-address-wait/build.py.
extension Horizon5AddressWait {{
    static let sourceDigest = "{sha256(before).hexdigest()}"
    static let resultDigest = "{sha256(module).hexdigest()}"
    static let originalSize = {len(before)}
    static let repairedSize = {len(module)}
    static let newSectionOffset = 0x{new_section:x}
    static let originalUnwindRange = 0x{old_unwind_offset:x}..<0x{old_unwind_offset + old_unwind_size:x}

    static let headerAndEntryEdits: [(Int, [UInt8])] = [
{rows}
    ]

    static let newUnwind = "{unwind_tail}"
    static let sectionData = """
{lines}
    """
}}
'''
(root / "Sources/CellCore/Launch/Horizon5AddressWaitBinary.swift").write_text(swift)
