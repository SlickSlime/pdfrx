import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Merges byte-identical indirect objects in a PDF and renumbers what remains.
///
/// Some operations duplicate shared resources instead of referencing them. Wrapping a page in a form XObject
/// (see `PdfDocument.invertColors`) is one: pdfium copies the page's resources into every XObject, so a document
/// whose pages share one embedded font ends up carrying one copy of that font per page.
///
/// Objects are merged only when their bytes are identical, and merging is repeated until it reaches a fixed
/// point, so a shared font program collapses first, then the now-identical font descriptors that referenced it,
/// then the font dictionaries, and so on.
///
/// This rewrites the whole file and therefore needs it in memory. If [pdfBytes] cannot be parsed with confidence
/// it is returned unchanged: shrinking a file is never worth risking corrupting it.
Uint8List deduplicatePdfObjects(Uint8List pdfBytes) {
  try {
    final document = _PdfFile.parse(pdfBytes);
    if (document == null) return pdfBytes;
    return document.deduplicated() ?? pdfBytes;
  } catch (_) {
    // Any malformed construct lands here; the input is still a perfectly good PDF.
    return pdfBytes;
  }
}

/// One indirect object, split so that references can be rewritten without touching stream data.
class _PdfObject {
  _PdfObject({required this.number, required this.head, required this.streamData});

  final int number;

  /// The object's body up to the `stream` keyword, or the whole body when there is no stream.
  Uint8List head;

  /// Raw stream bytes, or null when the object has no stream.
  final Uint8List? streamData;
}

class _PdfFile {
  _PdfFile._(this.bytes, this.header, this.objects, this.trailer);

  final Uint8List bytes;
  final Uint8List header;
  final Map<int, _PdfObject> objects;
  final Uint8List trailer;

  static Uint8List _ascii(String s) => Uint8List.fromList(ascii.encode(s));

  static int? _indexOf(Uint8List haystack, List<int> needle, [int start = 0]) {
    if (needle.isEmpty || start < 0) return null;
    outer:
    for (var i = start; i <= haystack.length - needle.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return null;
  }

  static int? _lastIndexOf(Uint8List haystack, List<int> needle) {
    outer:
    for (var i = haystack.length - needle.length; i >= 0; i--) {
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return null;
  }

  static bool _isWhitespace(int c) => c == 0x20 || c == 0x0a || c == 0x0d || c == 0x09 || c == 0x00 || c == 0x0c;
  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  /// Parses the cross-reference table(s) and every object they point at.
  ///
  /// Only classic cross-reference tables are handled; a document using cross-reference streams or object streams
  /// returns null and is left alone.
  static _PdfFile? parse(Uint8List bytes) {
    final startxrefPos = _lastIndexOf(bytes, _ascii('startxref'));
    if (startxrefPos == null) return null;

    var cursor = startxrefPos + 'startxref'.length;
    while (cursor < bytes.length && _isWhitespace(bytes[cursor])) {
      cursor++;
    }
    final digitsStart = cursor;
    while (cursor < bytes.length && _isDigit(bytes[cursor])) {
      cursor++;
    }
    if (cursor == digitsStart) return null;
    var xrefOffset = int.parse(ascii.decode(bytes.sublist(digitsStart, cursor)));

    final offsets = <int, int>{};
    Uint8List? trailer;
    final visited = <int>{};

    while (true) {
      if (!visited.add(xrefOffset) || xrefOffset <= 0 || xrefOffset >= bytes.length) return null;
      final section = _parseXrefSection(bytes, xrefOffset);
      if (section == null) return null;

      // Earlier tables in the /Prev chain must not override the newer entries already collected.
      for (final entry in section.offsets.entries) {
        offsets.putIfAbsent(entry.key, () => entry.value);
      }
      trailer ??= section.trailer;

      // A hybrid-reference file keeps some objects only in a cross-reference stream, and an encrypted file
      // has per-object keys that renumbering would invalidate. Neither can be rewritten safely from here.
      if (_indexOf(section.trailer, _ascii('/XRefStm')) != null) return null;
      if (_indexOf(section.trailer, _ascii('/Encrypt')) != null) return null;

      final prev = _dictInt(section.trailer, '/Prev');
      if (prev == null) break;
      xrefOffset = prev;
    }
    final objects = <int, _PdfObject>{};
    for (final entry in offsets.entries) {
      final object = _parseObject(bytes, entry.key, entry.value);
      if (object == null) return null;
      // Objects packed into an object stream are not visible to this parser, so a document using them would
      // lose whatever the stream holds.
      if (_indexOf(object.head, _ascii('/ObjStm')) != null) return null;
      objects[entry.key] = object;
    }
    if (objects.isEmpty) return null;

    final headerEnd = _indexOf(bytes, _ascii('obj'));
    if (headerEnd == null) return null;
    var headerStop = headerEnd;
    // Back up over the "N G obj" that starts the first object.
    while (headerStop > 0 && !_isWhitespace(bytes[headerStop - 1])) {
      headerStop--;
    }
    while (headerStop > 0 && (_isWhitespace(bytes[headerStop - 1]) || _isDigit(bytes[headerStop - 1]))) {
      headerStop--;
    }

    return _PdfFile._(bytes, bytes.sublist(0, headerStop), objects, trailer);
  }

  static ({Map<int, int> offsets, Uint8List trailer})? _parseXrefSection(Uint8List bytes, int offset) {
    if (_indexOf(bytes, _ascii('xref'), offset) != offset) return null; // cross-reference stream: unsupported
    var cursor = offset + 'xref'.length;
    final offsets = <int, int>{};

    while (true) {
      while (cursor < bytes.length && _isWhitespace(bytes[cursor])) {
        cursor++;
      }
      if (cursor >= bytes.length) return null;
      if (!_isDigit(bytes[cursor])) break; // start of the trailer keyword

      final start = _readInt(bytes, cursor);
      if (start == null) return null;
      cursor = start.end;
      while (cursor < bytes.length && _isWhitespace(bytes[cursor])) {
        cursor++;
      }
      final count = _readInt(bytes, cursor);
      if (count == null) return null;
      cursor = count.end;

      for (var i = 0; i < count.value; i++) {
        while (cursor < bytes.length && _isWhitespace(bytes[cursor])) {
          cursor++;
        }
        final entryOffset = _readInt(bytes, cursor);
        if (entryOffset == null) return null;
        cursor = entryOffset.end;
        while (cursor < bytes.length && _isWhitespace(bytes[cursor])) {
          cursor++;
        }
        final generation = _readInt(bytes, cursor);
        if (generation == null) return null;
        cursor = generation.end;
        while (cursor < bytes.length && _isWhitespace(bytes[cursor])) {
          cursor++;
        }
        final kind = bytes[cursor++];
        if (kind == 0x6e /* n */ && generation.value == 0) {
          offsets[start.value + i] = entryOffset.value;
        } else if (kind != 0x66 /* f */) {
          return null;
        }
      }
    }

    final trailerPos = _indexOf(bytes, _ascii('trailer'), cursor);
    if (trailerPos == null) return null;
    final dictStart = _indexOf(bytes, _ascii('<<'), trailerPos);
    if (dictStart == null) return null;
    final dictEnd = _matchDictionary(bytes, dictStart);
    if (dictEnd == null) return null;
    return (offsets: offsets, trailer: bytes.sublist(dictStart, dictEnd));
  }

  static ({int value, int end})? _readInt(Uint8List bytes, int start) {
    var cursor = start;
    while (cursor < bytes.length && _isDigit(bytes[cursor])) {
      cursor++;
    }
    if (cursor == start) return null;
    return (value: int.parse(ascii.decode(bytes.sublist(start, cursor))), end: cursor);
  }

  /// Returns the offset just past the `>>` closing the dictionary that starts at [start].
  static int? _matchDictionary(Uint8List bytes, int start) {
    var depth = 0;
    var cursor = start;
    while (cursor < bytes.length - 1) {
      final c = bytes[cursor];
      if (c == 0x28 /* ( */ ) {
        cursor = _skipLiteralString(bytes, cursor);
        continue;
      }
      if (c == 0x3c && bytes[cursor + 1] == 0x3c) {
        depth++;
        cursor += 2;
        continue;
      }
      if (c == 0x3e && bytes[cursor + 1] == 0x3e) {
        depth--;
        cursor += 2;
        if (depth == 0) return cursor;
        continue;
      }
      cursor++;
    }
    return null;
  }

  /// Skips a `(...)` literal string, honouring escapes and nested parentheses.
  static int _skipLiteralString(Uint8List bytes, int start) {
    var cursor = start + 1;
    var depth = 1;
    while (cursor < bytes.length) {
      final c = bytes[cursor];
      if (c == 0x5c /* \ */ ) {
        cursor += 2;
        continue;
      }
      if (c == 0x28) depth++;
      if (c == 0x29) {
        depth--;
        if (depth == 0) return cursor + 1;
      }
      cursor++;
    }
    return cursor;
  }

  static int? _dictInt(Uint8List dict, String key) {
    final pos = _indexOf(dict, _ascii(key));
    if (pos == null) return null;
    var cursor = pos + key.length;
    while (cursor < dict.length && _isWhitespace(dict[cursor])) {
      cursor++;
    }
    return _readInt(dict, cursor)?.value;
  }

  static _PdfObject? _parseObject(Uint8List bytes, int number, int offset) {
    if (offset <= 0 || offset >= bytes.length) return null;
    final objPos = _indexOf(bytes, _ascii('obj'), offset);
    if (objPos == null || objPos > offset + 32) return null;
    final bodyStart = objPos + 'obj'.length;

    final streamPos = _indexOf(bytes, _ascii('stream'), bodyStart);
    final endobjPos = _indexOf(bytes, _ascii('endobj'), bodyStart);
    if (endobjPos == null) return null;

    if (streamPos == null || streamPos > endobjPos) {
      return _PdfObject(number: number, head: bytes.sublist(bodyStart, endobjPos), streamData: null);
    }

    // Stream data starts after the EOL that follows the `stream` keyword.
    var dataStart = streamPos + 'stream'.length;
    if (dataStart < bytes.length && bytes[dataStart] == 0x0d) dataStart++;
    if (dataStart < bytes.length && bytes[dataStart] == 0x0a) dataStart++;

    final head = bytes.sublist(bodyStart, streamPos);
    final length = _dictInt(head, '/Length');
    int dataEnd;
    if (length != null && dataStart + length <= bytes.length) {
      dataEnd = dataStart + length;
      // Trust /Length only if `endstream` really follows it.
      final check = _indexOf(bytes, _ascii('endstream'), dataEnd);
      if (check == null || check > dataEnd + 4) {
        final fallback = _indexOf(bytes, _ascii('endstream'), dataStart);
        if (fallback == null) return null;
        dataEnd = fallback;
      }
    } else {
      // Indirect /Length: fall back to locating the terminator.
      final fallback = _indexOf(bytes, _ascii('endstream'), dataStart);
      if (fallback == null) return null;
      dataEnd = fallback;
    }
    if (dataEnd < dataStart) return null;

    return _PdfObject(number: number, head: head, streamData: bytes.sublist(dataStart, dataEnd));
  }

  /// Rewrites every `N 0 R` reference in [head] using [remap], leaving strings untouched.
  static Uint8List _remapReferences(Uint8List head, Map<int, int> remap) {
    final out = BytesBuilder();
    var cursor = 0;
    while (cursor < head.length) {
      final c = head[cursor];
      if (c == 0x28) {
        final end = _skipLiteralString(head, cursor);
        out.add(head.sublist(cursor, end));
        cursor = end;
        continue;
      }
      if (_isDigit(c) && (cursor == 0 || !_isDigit(head[cursor - 1]))) {
        final reference = _readReference(head, cursor);
        if (reference != null) {
          final target = remap[reference.number] ?? reference.number;
          out.add(_ascii('$target 0 R'));
          cursor = reference.end;
          continue;
        }
      }
      out.addByte(c);
      cursor++;
    }
    return out.toBytes();
  }

  static ({int number, int end})? _readReference(Uint8List bytes, int start) {
    final number = _readInt(bytes, start);
    if (number == null) return null;
    var cursor = number.end;
    if (cursor >= bytes.length || !_isWhitespace(bytes[cursor])) return null;
    while (cursor < bytes.length && _isWhitespace(bytes[cursor])) {
      cursor++;
    }
    final generation = _readInt(bytes, cursor);
    if (generation == null || generation.value != 0) return null;
    cursor = generation.end;
    if (cursor >= bytes.length || !_isWhitespace(bytes[cursor])) return null;
    while (cursor < bytes.length && _isWhitespace(bytes[cursor])) {
      cursor++;
    }
    if (cursor >= bytes.length || bytes[cursor] != 0x52 /* R */ ) return null;
    return (number: number.value, end: cursor + 1);
  }

  /// Collapses identical objects, then writes the file back out.
  Uint8List? deduplicated() {
    final remap = <int, int>{};

    // Merging changes object bodies, which can make their referrers identical in turn, so repeat to a fixed point.
    while (true) {
      final byContent = <String, int>{};
      final round = <int, int>{};
      final numbers = objects.keys.toList()..sort();
      for (final number in numbers) {
        if (remap.containsKey(number)) continue;
        final object = objects[number]!;
        final key = _contentKey(object);
        final existing = byContent[key];
        if (existing == null) {
          byContent[key] = number;
        } else {
          round[number] = existing;
        }
      }
      if (round.isEmpty) break;

      remap.addAll(round);
      for (final number in objects.keys) {
        if (remap.containsKey(number)) continue;
        objects[number]!.head = _remapReferences(objects[number]!.head, round);
      }
    }

    if (remap.isEmpty) return null; // nothing to gain; keep the original bytes

    // Renumber what survives so the file has no gaps.
    final kept = objects.keys.where((n) => !remap.containsKey(n)).toList()..sort();
    final renumber = <int, int>{for (var i = 0; i < kept.length; i++) kept[i]: i + 1};
    final finalMap = <int, int>{
      for (final entry in renumber.entries) entry.key: entry.value,
      for (final entry in remap.entries) entry.key: renumber[entry.value] ?? entry.value,
    };

    final out = BytesBuilder()..add(header);
    final offsets = <int, int>{};
    for (final number in kept) {
      final object = objects[number]!;
      final newNumber = renumber[number]!;
      offsets[newNumber] = out.length;
      out.add(_ascii('$newNumber 0 obj'));
      out.add(_remapReferences(object.head, finalMap));
      final data = object.streamData;
      if (data != null) {
        out.add(_ascii('stream\n'));
        out.add(data);
        out.add(_ascii('\nendstream'));
      }
      out.add(_ascii('\nendobj\n'));
    }

    final xrefOffset = out.length;
    out.add(_ascii('xref\n0 ${kept.length + 1}\n'));
    out.add(_ascii('0000000000 65535 f \n'));
    for (var i = 1; i <= kept.length; i++) {
      out.add(_ascii('${offsets[i]!.toString().padLeft(10, '0')} 00000 n \n'));
    }

    final newTrailer = _remapReferences(trailer, finalMap);
    out.add(_ascii('trailer\n'));
    out.add(_withSize(newTrailer, kept.length + 1));
    out.add(_ascii('\nstartxref\n$xrefOffset\n%%EOF\n'));

    // Every reference must still resolve; if the rewrite dropped anything, keep the original file.
    final live = renumber.values.toSet();
    for (final number in kept) {
      if (!_referencesResolve(_remapReferences(objects[number]!.head, finalMap), live)) return null;
    }
    if (!_referencesResolve(newTrailer, live)) return null;

    return out.toBytes();
  }

  /// Checks that every `N 0 R` in [head] points at an object that still exists.
  static bool _referencesResolve(Uint8List head, Set<int> live) {
    var cursor = 0;
    while (cursor < head.length) {
      final c = head[cursor];
      if (c == 0x28) {
        cursor = _skipLiteralString(head, cursor);
        continue;
      }
      if (_isDigit(c) && (cursor == 0 || !_isDigit(head[cursor - 1]))) {
        final reference = _readReference(head, cursor);
        if (reference != null) {
          if (!live.contains(reference.number)) return false;
          cursor = reference.end;
          continue;
        }
      }
      cursor++;
    }
    return true;
  }

  /// Replaces the trailer's /Size, which changes when objects are merged away.
  static Uint8List _withSize(Uint8List trailer, int size) {
    final pos = _indexOf(trailer, _ascii('/Size'));
    if (pos == null) return trailer;
    var cursor = pos + '/Size'.length;
    while (cursor < trailer.length && _isWhitespace(trailer[cursor])) {
      cursor++;
    }
    final value = _readInt(trailer, cursor);
    if (value == null) return trailer;
    return (BytesBuilder()
          ..add(trailer.sublist(0, pos))
          ..add(_ascii('/Size $size'))
          ..add(trailer.sublist(value.end)))
        .toBytes();
  }

  /// Identity of an object for merging purposes: its body plus its stream bytes, hashed so that merging a
  /// document full of large embedded fonts does not need a second copy of it in memory.
  static String _contentKey(_PdfObject object) {
    final data = object.streamData;
    final headDigest = sha256.convert(object.head);
    if (data == null) return '$headDigest';
    return '$headDigest|${sha256.convert(data)}';
  }
}
