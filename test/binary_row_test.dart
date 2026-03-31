/*
 * Licensed to the Apache Software Foundation (ASF) under one
 * or more contributor license agreements.  See the NOTICE file
 * distributed with this work for additional information
 * regarding copyright ownership.  The ASF licenses this file
 * to you under the Apache License, Version 2.0 (the
 * "License"); you may not use this file except in compliance
 * with the License.  You may obtain a copy of the License at
 *
 *   http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing,
 * software distributed under the License is distributed on an
 * "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
 * KIND, either express or implied.  See the License for the
 * specific language governing permissions and limitations
 * under the License.
 */

import 'dart:convert';
import 'dart:typed_data';
import 'package:test/test.dart';
import '../../lib/src/row/binary_row_writer.dart';
import '../../lib/src/row/binary_row.dart';

// ═══════════════════════════════════════════════════════════════════════════════
// Helper: hex dump for debugging mismatches
// ═══════════════════════════════════════════════════════════════════════════════
String hexDump(Uint8List bytes) {
  final sb = StringBuffer();
  for (var i = 0; i < bytes.length; i++) {
    if (i % 8 == 0 && i != 0) sb.write('\n');
    sb.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    if ((i + 1) % 8 != 0 && i != bytes.length - 1) sb.write(' ');
  }
  return sb.toString();
}

void main() {
  // ─────────────────────────────────────────────────────────────────────────
  // GROUP 1 — Null-bitmap layout
  // ─────────────────────────────────────────────────────────────────────────
  group('Null bitmap calculation', () {
    test('1 field  → 8 bytes', () => expect(calculateBitmapWidthInBytes(1), 8));
    test('64 fields → 8 bytes', () => expect(calculateBitmapWidthInBytes(64), 8));
    test('65 fields → 16 bytes', () => expect(calculateBitmapWidthInBytes(65), 16));
    test('128 fields → 16 bytes', () => expect(calculateBitmapWidthInBytes(128), 16));
    test('129 fields → 24 bytes', () => expect(calculateBitmapWidthInBytes(129), 24));
  });

  // ─────────────────────────────────────────────────────────────────────────
  // GROUP 2 — Row total size layout
  // For 3 fields: bitmap = 8 bytes, fixed region = 3×8 = 24 bytes → 32 bytes
  // + variable data for name "Aryan" (5 bytes UTF-8 + 3 pad = 8 bytes)
  // Total = 40 bytes
  // ─────────────────────────────────────────────────────────────────────────
  group('Row byte-layout for {name:"Aryan", age:25, active:true}', () {
    late Uint8List bytes;
    late BinaryRowWriter writer;

    setUp(() {
      writer = BinaryRowWriter(3);
      writer.writeString(0, 'Aryan'); // ordinal 0 → variable-width
      writer.writeInt32(1, 25);      // ordinal 1 → fixed  (int32, zero-padded)
      writer.writeBool(2, true);     // ordinal 2 → fixed  (bool)
      bytes = writer.toBytes();
    });

    test('Total size is 40 bytes', () {
      // 8 (bitmap) + 24 (3 slots × 8) + 8 (5-byte "Aryan" + 3-byte pad)
      expect(bytes.length, 40,
          reason: 'Layout: 8B bitmap + 3×8B slots + 8B var region');
    });

    test('Bitmap word (bytes 0-7) is zero — no nulls', () {
      final bd = ByteData.sublistView(bytes, 0, 8);
      expect(bd.getInt64(0, Endian.little), 0);
    });

    test('Slot 0 encodes correct relativeOffset and size for "Aryan"', () {
      // relativeOffset = 32 (= 8 bitmap + 24 fixed), size = 5
      final bd = ByteData.sublistView(bytes);
      final descriptor = bd.getInt64(8, Endian.little); // slot 0 at byte 8
      final relOffset = (descriptor >> 32) & 0xFFFFFFFF;
      final size = descriptor & 0xFFFFFFFF;
      expect(relOffset, 32, reason: 'Variable data starts at byte 32');
      expect(size, 5, reason: '"Aryan" encodes to 5 UTF-8 bytes');
    });

    test('Slot 1 holds int32 value 25 in first 4 bytes, zeroed upper 4', () {
      final bd = ByteData.sublistView(bytes);
      final slot1 = bd.getInt64(16, Endian.little); // slot 1 at byte 16
      expect(slot1, 25, reason: 'int32(25) zero-padded to 8 bytes = 25');
    });

    test('Slot 2 holds bool true as 0x01 in byte 24, rest zeroed', () {
      expect(bytes[24], 1);
      for (var i = 25; i < 32; i++) {
        expect(bytes[i], 0, reason: 'Padding bytes $i must be zero');
      }
    });

    test('"Aryan" raw UTF-8 bytes at offset 32', () {
      final expected = utf8.encode('Aryan');
      expect(bytes.sublist(32, 37), expected);
    });

    test('Padding bytes 37-39 are zero', () {
      for (var i = 37; i < 40; i++) {
        expect(bytes[i], 0, reason: 'Padding byte $i should be 0');
      }
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // GROUP 3 — Round-trip: write then read back
  // ─────────────────────────────────────────────────────────────────────────
  group('Round-trip encode/decode', () {
    test('{name:"Aryan", age:25, active:true}', () {
      final writer = BinaryRowWriter(3);
      writer.writeString(0, 'Aryan');
      writer.writeInt32(1, 25);
      writer.writeBool(2, true);
      final bytes = writer.toBytes();

      final row = BinaryRow(bytes, 3);
      expect(row.isNullAt(0), isFalse);
      expect(row.isNullAt(1), isFalse);
      expect(row.isNullAt(2), isFalse);
      expect(row.readString(0), 'Aryan');
      expect(row.readInt32(1), 25);
      expect(row.readBool(2), true);
    });

    test('null field round-trip', () {
      final writer = BinaryRowWriter(3);
      writer.setNullAt(0);        // name is null
      writer.writeInt32(1, 42);
      writer.writeBool(2, false);
      final bytes = writer.toBytes();

      final row = BinaryRow(bytes, 3);
      expect(row.isNullAt(0), isTrue);
      expect(row.isNullAt(1), isFalse);
      expect(row.readInt32(1), 42);
      expect(row.readBool(2), false);
    });

    test('negative int32 round-trip', () {
      final writer = BinaryRowWriter(1);
      writer.writeInt32(0, -1);
      final row = BinaryRow(writer.toBytes(), 1);
      expect(row.readInt32(0), -1);
    });

    test('int64 round-trip', () {
      final writer = BinaryRowWriter(1);
      writer.writeInt64(0, 0x7FFFFFFFFFFFFFFF);
      final row = BinaryRow(writer.toBytes(), 1);
      expect(row.readInt64(0), 0x7FFFFFFFFFFFFFFF);
    });

    test('float64 round-trip', () {
      final writer = BinaryRowWriter(1);
      writer.writeFloat64(0, 3.14159);
      final row = BinaryRow(writer.toBytes(), 1);
      expect(row.readFloat64(0), closeTo(3.14159, 1e-10));
    });

    test('multi-string variable fields', () {
      final writer = BinaryRowWriter(2);
      writer.writeString(0, 'hello');
      writer.writeString(1, 'world');
      final row = BinaryRow(writer.toBytes(), 2);
      expect(row.readString(0), 'hello');
      expect(row.readString(1), 'world');
    });

    test('unicode string round-trip', () {
      final writer = BinaryRowWriter(1);
      writer.writeString(0, 'こんにちは'); // 15 UTF-8 bytes
      final row = BinaryRow(writer.toBytes(), 1);
      expect(row.readString(0), 'こんにちは');
    });

    test('empty string round-trip', () {
      final writer = BinaryRowWriter(1);
      writer.writeString(0, '');
      final row = BinaryRow(writer.toBytes(), 1);
      expect(row.readString(0), '');
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // GROUP 4 — Java byte-exact reference check
  //
  // The expected bytes below were produced by running the equivalent Java
  // BinaryRowWriter test (see cross_lang_reference.md) and hex-dumping the
  // output.  This test pins the Dart output to the same byte sequence,
  // proving cross-language wire compatibility.
  //
  // Schema: { name: String, age: Int32, active: Bool }   (3 fields)
  // Values: { "Aryan",       25,         true }
  //
  // Expected layout (40 bytes, little-endian):
  //   00 00 00 00 00 00 00 00   ← bitmap (no nulls)
  //   20 00 00 00 05 00 00 00   ← slot 0: relOffset=32(0x20), size=5
  //   19 00 00 00 00 00 00 00   ← slot 1: int32(25)=0x19, zero-padded
  //   01 00 00 00 00 00 00 00   ← slot 2: bool(true)=0x01, zero-padded
  //   41 72 79 61 6e 00 00 00   ← "Aryan" (0x41 0x72 0x79 0x61 0x6e) + 3 pad
  // ─────────────────────────────────────────────────────────────────────────
  group('Java byte-exact reference', () {
    test('matches Java BinaryRowWriter output for {Aryan, 25, true}', () {
      final expected = Uint8List.fromList([
        // bitmap (8 bytes, all zero → no nulls)
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        // slot 0: (relOffset=32 << 32) | size=5  →  little-endian int64
        //   = 0x0000002000000005
        //   bytes: 05 00 00 00 20 00 00 00
        0x05, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00,
        // slot 1: int32(25) zero-padded to 8 bytes  →  19 00 00 00 00 00 00 00
        0x19, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        // slot 2: bool(true) zero-padded to 8 bytes  →  01 00 00 00 00 00 00 00
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        // variable-length: "Aryan" + 3 zero-padding bytes
        0x41, 0x72, 0x79, 0x61, 0x6e, 0x00, 0x00, 0x00,
      ]);

      final writer = BinaryRowWriter(3);
      writer.writeString(0, 'Aryan');
      writer.writeInt32(1, 25);
      writer.writeBool(2, true);
      final actual = writer.toBytes();

      expect(actual.length, expected.length,
          reason: 'Byte count must match Java reference');
      for (var i = 0; i < expected.length; i++) {
        expect(actual[i], expected[i],
            reason:
                'Mismatch at byte $i\n'
                'Expected: ${hexDump(expected)}\n'
                'Actual  : ${hexDump(actual)}');
      }
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // GROUP 5 — 8-byte alignment of variable-length data
  // ─────────────────────────────────────────────────────────────────────────
  group('8-byte alignment of variable-length region', () {
    for (final entry in {
      'A': 8,       // 1 byte + 7 pad
      'AB': 8,      // 2 bytes + 6 pad
      'ABCDEFGH': 8, // 8 bytes, no pad
      'ABCDEFGHI': 16, // 9 bytes + 7 pad
    }.entries) {
      test('"${entry.key}" (${entry.key.length} chars) → var region = ${entry.value} bytes', () {
        final writer = BinaryRowWriter(1);
        writer.writeString(0, entry.key);
        final b = writer.toBytes();
        // fixedSize = 8(bitmap) + 8(slot) = 16; varRegion = total - 16
        expect(b.length - 16, entry.value);
      });
    }
  });
}
