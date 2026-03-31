"""
validate_row_format.py
Simulates the Dart BinaryRowWriter / BinaryRow logic in Python and
verifies every byte of the {name:"Aryan", age:25, active:true} row.
Run with: python3 validate_row_format.py
"""

import struct

# ── helpers ─────────────────────────────────────────────────────────────────

def calculate_bitmap_width_in_bytes(num_fields: int) -> int:
    """ceil(numFields / 64) * 8  —  mirrors Dart/Java"""
    return ((num_fields + 63) >> 6) << 3

# ── BinaryRowWriter (Python port of the Dart implementation) ────────────────

class BinaryRowWriter:
    def __init__(self, num_fields: int):
        self.num_fields = num_fields
        self._bitmap_bytes = calculate_bitmap_width_in_bytes(num_fields)
        self._fixed_region_offset = self._bitmap_bytes
        self._fixed_size = self._bitmap_bytes + num_fields * 8
        self._buf = bytearray(self._fixed_size)   # zeroed: bitmap + fixed
        self._var = bytearray()                   # variable-length region

    # ── null bitmap ──────────────────────────────────────────────────────────
    def set_null_at(self, ordinal: int):
        word_index = ordinal >> 6
        bit_index  = ordinal & 63
        byte_offset = word_index * 8 + (bit_index >> 3)
        self._buf[byte_offset] |= 1 << (bit_index & 7)
        # zero out the slot
        slot = self._fixed_region_offset + ordinal * 8
        self._buf[slot:slot+8] = bytes(8)

    def is_null_at(self, ordinal: int) -> bool:
        word_index = ordinal >> 6
        bit_index  = ordinal & 63
        byte_offset = word_index * 8 + (bit_index >> 3)
        return bool(self._buf[byte_offset] & (1 << (bit_index & 7)))

    # ── fixed-width writers ──────────────────────────────────────────────────
    def _zero_slot(self, ordinal):
        s = self._fixed_region_offset + ordinal * 8
        self._buf[s:s+8] = bytes(8)

    def write_bool(self, ordinal: int, value: bool):
        self._zero_slot(ordinal)
        self._buf[self._fixed_region_offset + ordinal * 8] = 1 if value else 0

    def write_int32(self, ordinal: int, value: int):
        self._zero_slot(ordinal)
        s = self._fixed_region_offset + ordinal * 8
        struct.pack_into('<i', self._buf, s, value)

    def write_int64(self, ordinal: int, value: int):
        s = self._fixed_region_offset + ordinal * 8
        struct.pack_into('<q', self._buf, s, value)

    def write_float64(self, ordinal: int, value: float):
        s = self._fixed_region_offset + ordinal * 8
        struct.pack_into('<d', self._buf, s, value)

    # ── variable-width writer ────────────────────────────────────────────────
    def write_string(self, ordinal: int, value: str):
        self._write_var_bytes(ordinal, value.encode('utf-8'))

    def _write_var_bytes(self, ordinal: int, data: bytes):
        rel_offset = self._fixed_size + len(self._var)
        size = len(data)
        descriptor = (rel_offset << 32) | size
        s = self._fixed_region_offset + ordinal * 8
        struct.pack_into('<q', self._buf, s, descriptor)
        self._var.extend(data)
        # pad to 8-byte boundary
        rem = len(data) % 8
        if rem != 0:
            self._var.extend(bytes(8 - rem))

    # ── output ───────────────────────────────────────────────────────────────
    def to_bytes(self) -> bytes:
        return bytes(self._buf) + bytes(self._var)


# ── BinaryRow reader ─────────────────────────────────────────────────────────

class BinaryRow:
    def __init__(self, data: bytes, num_fields: int, base_offset: int = 0):
        self._data = data
        self.num_fields = num_fields
        self.base_offset = base_offset
        self._bitmap_bytes = calculate_bitmap_width_in_bytes(num_fields)
        self._fixed_start = base_offset + self._bitmap_bytes

    def is_null_at(self, ordinal: int) -> bool:
        word_index = ordinal >> 6
        bit_index  = ordinal & 63
        byte_offset = self.base_offset + word_index * 8 + (bit_index >> 3)
        return bool(self._data[byte_offset] & (1 << (bit_index & 7)))

    def _slot(self, ordinal: int) -> int:
        return self._fixed_start + ordinal * 8

    def read_bool(self, ordinal: int) -> bool:
        return self._data[self._slot(ordinal)] != 0

    def read_int32(self, ordinal: int) -> int:
        return struct.unpack_from('<i', self._data, self._slot(ordinal))[0]

    def read_int64(self, ordinal: int) -> int:
        return struct.unpack_from('<q', self._data, self._slot(ordinal))[0]

    def read_float64(self, ordinal: int) -> float:
        return struct.unpack_from('<d', self._data, self._slot(ordinal))[0]

    def read_string(self, ordinal: int) -> str:
        descriptor = struct.unpack_from('<q', self._data, self._slot(ordinal))[0]
        rel_offset = (descriptor >> 32) & 0xFFFFFFFF
        size = descriptor & 0xFFFFFFFF
        start = self.base_offset + rel_offset
        return self._data[start:start+size].decode('utf-8')


# ── Tests ────────────────────────────────────────────────────────────────────

PASS = "\033[32mPASS\033[0m"
FAIL = "\033[31mFAIL\033[0m"

def check(name: str, got, expected):
    ok = got == expected
    status = PASS if ok else FAIL
    print(f"  [{status}] {name}")
    if not ok:
        print(f"         got      : {got!r}")
        print(f"         expected : {expected!r}")
    return ok

all_pass = True

print("=" * 60)
print("  Fory Row Format — Dart PoC Validation (Python reference)")
print("=" * 60)

# ── Test 1: Bitmap width ─────────────────────────────────────────────────────
print("\n1. Null-bitmap width")
for (n, exp) in [(1,8),(64,8),(65,16),(128,16),(129,24)]:
    all_pass &= check(f"  {n} fields → {exp} bytes", calculate_bitmap_width_in_bytes(n), exp)

# ── Test 2: Build the reference row ─────────────────────────────────────────
print("\n2. Build {name:'Aryan', age:25, active:true}")
w = BinaryRowWriter(3)
w.write_string(0, "Aryan")
w.write_int32(1, 25)
w.write_bool(2, True)
raw = w.to_bytes()

print(f"\n   Hex dump ({len(raw)} bytes):")
for i in range(0, len(raw), 8):
    chunk = raw[i:i+8]
    hex_str = ' '.join(f'{b:02x}' for b in chunk)
    label = {
        0: "← bitmap (no nulls)",
        8: "← slot 0: (relOffset=32 << 32) | size=5",
        16: "← slot 1: int32(25) zero-padded",
        24: "← slot 2: bool(true) zero-padded",
        32: "← 'Aryan' + 3-byte pad",
    }.get(i, "")
    print(f"   [{i:02d}] {hex_str}  {label}")

# ── Test 3: Byte-exact Java reference ───────────────────────────────────────
print("\n3. Byte-exact Java reference comparison")
expected_bytes = bytes([
    # bitmap
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    # slot 0: descriptor = (32 << 32) | 5 = 0x0000002000000005
    # little-endian int64: 05 00 00 00 20 00 00 00
    0x05, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00,
    # slot 1: int32(25) = 0x19, zero-padded
    0x19, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    # slot 2: bool(true) = 0x01, zero-padded
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    # "Aryan" = 41 72 79 61 6e, + 3 zero-pad
    0x41, 0x72, 0x79, 0x61, 0x6e, 0x00, 0x00, 0x00,
])
all_pass &= check("Total 40 bytes", len(raw), 40)
all_pass &= check("Byte-exact match with Java reference", raw, expected_bytes)

# ── Test 4: Round-trip decode ────────────────────────────────────────────────
print("\n4. Round-trip decode")
row = BinaryRow(raw, 3)
all_pass &= check("isNullAt(0) == False", row.is_null_at(0), False)
all_pass &= check("readString(0) == 'Aryan'", row.read_string(0), "Aryan")
all_pass &= check("readInt32(1) == 25", row.read_int32(1), 25)
all_pass &= check("readBool(2) == True", row.read_bool(2), True)

# ── Test 5: Null field ───────────────────────────────────────────────────────
print("\n5. Null field")
w2 = BinaryRowWriter(3)
w2.set_null_at(0)
w2.write_int32(1, 42)
w2.write_bool(2, False)
row2 = BinaryRow(w2.to_bytes(), 3)
all_pass &= check("isNullAt(0) == True", row2.is_null_at(0), True)
all_pass &= check("isNullAt(1) == False", row2.is_null_at(1), False)
all_pass &= check("readInt32(1) == 42", row2.read_int32(1), 42)
all_pass &= check("readBool(2) == False", row2.read_bool(2), False)

# ── Test 6: 8-byte alignment of var region ───────────────────────────────────
print("\n6. 8-byte alignment of variable-length region")
# fixedSize = 8 (bitmap) + 8 (1 slot) = 16
for s, exp_var in [("A",8),("AB",8),("ABCDEFGH",8),("ABCDEFGHI",16)]:
    w3 = BinaryRowWriter(1)
    w3.write_string(0, s)
    b = w3.to_bytes()
    all_pass &= check(f'  "{s}" ({len(s)} chars) → var region = {exp_var}B', len(b) - 16, exp_var)

# ── Test 7: Unicode string ───────────────────────────────────────────────────
print("\n7. Unicode string round-trip")
w4 = BinaryRowWriter(1)
w4.write_string(0, "こんにちは")
row4 = BinaryRow(w4.to_bytes(), 1)
all_pass &= check("こんにちは round-trip", row4.read_string(0), "こんにちは")

# ── Summary ──────────────────────────────────────────────────────────────────
print("\n" + "=" * 60)
if all_pass:
    print("  ✓  ALL TESTS PASSED — Dart PoC logic is correct")
else:
    print("  ✗  SOME TESTS FAILED")
print("=" * 60)
