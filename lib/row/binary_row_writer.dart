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

/// Calculates bitmap width in bytes: ceil(numFields / 64) * 8
/// Each 64-field group occupies exactly one 8-byte (64-bit) word.
/// Mirrors Java: BitUtils.calculateBitmapWidthInBytes(numFields)
int calculateBitmapWidthInBytes(int numFields) {
  return ((numFields + 63) >> 6) << 3; // ceil(n/64)*8
}

/// Writes a single row in Fory standard row format.
///
/// Layout (all little-endian):
///   [ null-bitmap (bitmapWidthInBytes) ]
///   [ fixed-region: numFields × 8 bytes ]
///   [ variable-length data region ]
///
/// Fixed slots hold either:
///   - The value itself (bool/int8/int16/int32/int64/float32/float64), zero-padded to 8 bytes.
///   - A relative-offset descriptor for variable-width types:
///       bits 63..32 = relative byte offset from the START of this row
///       bits 31..0  = byte length of the data
///     Written as a little-endian int64: (relativeOffset << 32) | size
///
/// Null semantics: bit ordinal in the bitmap is SET (1) when the value IS null.
/// This mirrors the Java BinaryRow / BinaryRowWriter implementation.
class BinaryRowWriter {
  final int numFields;

  /// Width of the null-bitmap section in bytes.
  late final int _bitmapWidthInBytes;

  /// Byte offset where the fixed-width region begins (= bitmapWidthInBytes).
  late final int _fixedRegionOffset;

  /// Total size of bitmap + fixed-region (no variable data yet).
  late final int _fixedSize;

  /// Growing buffer: bitmap + fixed region + variable-length data.
  late final ByteData _fixedBuf; // pre-allocated for bitmap + fixed region
  final List<int> _varData = []; // accumulates variable-length bytes

  BinaryRowWriter(this.numFields) {
    _bitmapWidthInBytes = calculateBitmapWidthInBytes(numFields);
    _fixedRegionOffset = _bitmapWidthInBytes;
    _fixedSize = _bitmapWidthInBytes + numFields * 8;
    _fixedBuf = ByteData(_fixedSize); // zeroed by default
  }

  // ── Null-bitmap helpers ──────────────────────────────────────────────────

  /// Marks field [ordinal] as null (sets its bit in the bitmap).
  void setNullAt(int ordinal) {
    _assertValid(ordinal);
    final wordIndex = ordinal >> 6; // which 8-byte word
    final bitIndex = ordinal & 63; // which bit within that word
    final byteOffset = wordIndex * 8 + (bitIndex >> 3);
    final bitMask = 1 << (bitIndex & 7);
    final current = _fixedBuf.getUint8(byteOffset);
    _fixedBuf.setUint8(byteOffset, current | bitMask);
    // Zero out the slot so equality comparisons stay deterministic
    _setInt64LE(_fixedRegionOffset + ordinal * 8, 0);
  }

  bool isNullAt(int ordinal) {
    final wordIndex = ordinal >> 6;
    final bitIndex = ordinal & 63;
    final byteOffset = wordIndex * 8 + (bitIndex >> 3);
    final bitMask = 1 << (bitIndex & 7);
    return (_fixedBuf.getUint8(byteOffset) & bitMask) != 0;
  }

  // ── Fixed-width field writers ────────────────────────────────────────────

  void writeBool(int ordinal, bool value) {
    _assertValid(ordinal);
    _setInt64LE(_fixedRegionOffset + ordinal * 8, 0); // zero-pad first
    _fixedBuf.setUint8(_fixedRegionOffset + ordinal * 8, value ? 1 : 0);
  }

  void writeInt8(int ordinal, int value) {
    _assertValid(ordinal);
    _setInt64LE(_fixedRegionOffset + ordinal * 8, 0);
    _fixedBuf.setInt8(_fixedRegionOffset + ordinal * 8, value);
  }

  void writeInt16(int ordinal, int value) {
    _assertValid(ordinal);
    _setInt64LE(_fixedRegionOffset + ordinal * 8, 0);
    _fixedBuf.setInt16(_fixedRegionOffset + ordinal * 8, value, Endian.little);
  }

  void writeInt32(int ordinal, int value) {
    _assertValid(ordinal);
    _setInt64LE(_fixedRegionOffset + ordinal * 8, 0);
    _fixedBuf.setInt32(_fixedRegionOffset + ordinal * 8, value, Endian.little);
  }

  void writeInt64(int ordinal, int value) {
    _assertValid(ordinal);
    _fixedBuf.setInt64(_fixedRegionOffset + ordinal * 8, value, Endian.little);
  }

  void writeFloat32(int ordinal, double value) {
    _assertValid(ordinal);
    _setInt64LE(_fixedRegionOffset + ordinal * 8, 0);
    _fixedBuf.setFloat32(
        _fixedRegionOffset + ordinal * 8, value, Endian.little);
  }

  void writeFloat64(int ordinal, double value) {
    _assertValid(ordinal);
    _fixedBuf.setFloat64(
        _fixedRegionOffset + ordinal * 8, value, Endian.little);
  }

  // ── Variable-width field writers ─────────────────────────────────────────

  /// Writes a UTF-8 encoded string into the variable-length region.
  /// The fixed slot receives: (relativeOffset << 32) | byteLength  (little-endian int64)
  ///
  /// "relative offset" = offset from the start of this row's byte array.
  void writeString(int ordinal, String value) {
    _assertValid(ordinal);
    final bytes = utf8.encode(value);
    _writeVarBytes(ordinal, bytes);
  }

  /// Writes raw bytes into the variable-length region.
  void writeBytes(int ordinal, Uint8List bytes) {
    _assertValid(ordinal);
    _writeVarBytes(ordinal, bytes);
  }

  void _writeVarBytes(int ordinal, List<int> bytes) {
    // relativeOffset = fixedSize + current varData length
    final relativeOffset = _fixedSize + _varData.length;
    final size = bytes.length;
    // Pack into a single 64-bit descriptor: (offset << 32) | size
    // Written as a little-endian int64 in the fixed slot.

    // Mask size to 32 bits explicitly — guards against dart2js 53-bit integer
    // truncation on web targets. Deterministic on all Dart platforms.
   final descriptor = (relativeOffset << 32) | (size & 0xFFFFFFFF);
    _fixedBuf.setInt64(
        _fixedRegionOffset + ordinal * 8, descriptor, Endian.little);
    _varData.addAll(bytes);
    // Pad variable-length region to 8-byte boundary for alignment
    final rem = bytes.length % 8;
    if (rem != 0) {
      for (var i = 0; i < 8 - rem; i++) {
        _varData.add(0);
      }
    }
  }

  // ── Output ───────────────────────────────────────────────────────────────

  /// Returns the complete serialized row as a [Uint8List].
  Uint8List toBytes() {
    final total = _fixedSize + _varData.length;
    final out = Uint8List(total);
    // Copy bitmap + fixed region
    out.setRange(0, _fixedSize, _fixedBuf.buffer.asUint8List(0, _fixedSize));
    // Copy variable-length data
    if (_varData.isNotEmpty) {
      out.setRange(_fixedSize, total, _varData);
    }
    return out;
  }

  // ── Internal helpers ─────────────────────────────────────────────────────

  void _setInt64LE(int offset, int value) {
    _fixedBuf.setInt64(offset, value, Endian.little);
  }

  void _assertValid(int ordinal) {
    assert(ordinal >= 0 && ordinal < numFields,
        'ordinal $ordinal out of range [0, $numFields)');
  }
}
