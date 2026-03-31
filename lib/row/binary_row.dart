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
import 'binary_row_writer.dart' show calculateBitmapWidthInBytes;

/// Read-only view of a Fory standard row-format byte buffer.
///
/// Mirrors the Java [BinaryRow] API surface for random field access.
/// The caller supplies:
///   - the raw [Uint8List] buffer,
///   - [numFields] (must match what was used during writing),
///   - optional [baseOffset] (default 0) if the row is embedded inside a
///     larger buffer.
class BinaryRow {
  final int numFields;
  final int baseOffset;

  late final int _bitmapWidthInBytes;
  late final int _fixedRegionStart; // = baseOffset + bitmapWidthInBytes
  late final ByteData _bd;

  BinaryRow(Uint8List buffer, this.numFields, {this.baseOffset = 0}) {
    _bitmapWidthInBytes = calculateBitmapWidthInBytes(numFields);
    _fixedRegionStart = baseOffset + _bitmapWidthInBytes;
    _bd = ByteData.sublistView(buffer);
  }

  // ── Null check ───────────────────────────────────────────────────────────

  bool isNullAt(int ordinal) {
    final wordIndex = ordinal >> 6;
    final bitIndex = ordinal & 63;
    final byteOffset = baseOffset + wordIndex * 8 + (bitIndex >> 3);
    final bitMask = 1 << (bitIndex & 7);
    return (_bd.getUint8(byteOffset) & bitMask) != 0;
  }

  // ── Fixed-width field readers ────────────────────────────────────────────

  bool readBool(int ordinal) {
    return _bd.getUint8(_slotOffset(ordinal)) != 0;
  }

  int readInt8(int ordinal) {
    return _bd.getInt8(_slotOffset(ordinal));
  }

  int readInt16(int ordinal) {
    return _bd.getInt16(_slotOffset(ordinal), Endian.little);
  }

  int readInt32(int ordinal) {
    return _bd.getInt32(_slotOffset(ordinal), Endian.little);
  }

  int readInt64(int ordinal) {
    return _bd.getInt64(_slotOffset(ordinal), Endian.little);
  }

  double readFloat32(int ordinal) {
    return _bd.getFloat32(_slotOffset(ordinal), Endian.little);
  }

  double readFloat64(int ordinal) {
    return _bd.getFloat64(_slotOffset(ordinal), Endian.little);
  }

  // ── Variable-width field readers ─────────────────────────────────────────

  /// Reads the raw bytes for a variable-width field.
  /// The slot holds: (relativeOffset << 32) | byteLength  (little-endian int64)
  Uint8List readBytes(int ordinal) {
    final descriptor = _bd.getInt64(_slotOffset(ordinal), Endian.little);
    final relOffset = (descriptor >> 32) & 0xFFFFFFFF; // >>> = unsigned right-shift
    final size = descriptor & 0xFFFFFFFF;
    // relOffset is relative to the START of the row (i.e. baseOffset).
    return Uint8List.sublistView(
        _bd.buffer.asUint8List(), baseOffset + relOffset, baseOffset + relOffset + size);
  }

  /// Reads a UTF-8 encoded string from a variable-width slot.
  String readString(int ordinal) {
    return utf8.decode(readBytes(ordinal));
  }

  // ── Internal helpers ─────────────────────────────────────────────────────

  int _slotOffset(int ordinal) => _fixedRegionStart + ordinal * 8;
}
