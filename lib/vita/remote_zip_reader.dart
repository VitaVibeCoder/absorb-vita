// From Absorb Vita, Copyright (c) 2026 psychomantium, MIT License.
// https://github.com/psychomantium/absorb-vita - see NOTICE.md.
// Modified 2026-12-28: uses Absorb's ApiService and package:http.

import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../services/api_service.dart';
import 'zip_reader.dart';

/// Reads a ZIP/CBZ/EPUB archive directly from an Audiobookshelf item file
/// with HTTP Range requests: only the central directory, local headers, and
/// the requested page/chapter are downloaded. This lets large manga volumes
/// open immediately without downloading hundreds of MB first.
class RemoteZipReader implements ZipContent {
  final ApiService api;
  final String itemId;
  final String ino;
  final int size;
  @override
  final List<ZipEntry> entries;
  final Map<String, ZipEntry> _byName;

  RemoteZipReader._(this.api, this.itemId, this.ino, this.size, this.entries)
      : _byName = {for (final e in entries) e.name: e};

  static Future<RemoteZipReader> open(
    ApiService api,
    String itemId,
    String ino,
  ) async {
    // Ask for one byte: the reply gives the file's size and shows that the
    // server honours Range. If it does not, the caller downloads instead.
    final probe = await _get(api, itemId, ino, 0, 0);
    await probe.stream.listen(null).cancel();
    final size = probe.statusCode == 206
        ? int.tryParse(probe.headers['content-range']?.split('/').last ?? '')
        : null;
    if (size == null) {
      throw const ZipFormatException('Server does not support Range requests');
    }
    if (size < 22) throw const ZipFormatException('Not a ZIP archive');
    final tailLen = size > 65557 ? 65557 : size;
    final tailStart = size - tailLen;
    final tail = await _fetchRange(api, itemId, ino, size, tailStart, size - 1);
    final eocd = parseZipEocd(tail);
    if (eocd.centralDirOffset + eocd.centralDirSize > size) {
      throw const ZipFormatException('Remote ZIP central directory is invalid');
    }
    final cd = await _fetchRange(api, itemId, ino, size, eocd.centralDirOffset,
        eocd.centralDirOffset + eocd.centralDirSize - 1);
    final entries = parseZipCentralDirectory(cd);
    return RemoteZipReader._(api, itemId, ino, size, entries);
  }

  static Future<http.StreamedResponse> _get(
      ApiService api, String itemId, String ino, int start, int end) {
    final base = api.baseUrl.endsWith('/')
        ? api.baseUrl.substring(0, api.baseUrl.length - 1)
        : api.baseUrl;
    final request = http.Request(
        'GET', Uri.parse('$base/api/items/$itemId/file/$ino?token=${api.token}'));
    request.headers.addAll(api.mediaHeaders);
    request.headers['Range'] = 'bytes=$start-$end';
    return request.send().timeout(const Duration(seconds: 20));
  }

  static Future<Uint8List> _fetchRange(
    ApiService api,
    String itemId,
    String ino,
    int size,
    int start,
    int end,
  ) async {
    if (start < 0 || end < start || end >= size) {
      throw const ZipFormatException('ZIP range is out of bounds');
    }
    final resp = await _get(api, itemId, ino, start, end);
    if (resp.statusCode != 206) {
      await resp.stream.listen(null).cancel();
      throw ZipFormatException(
          'Server did not return a partial response (HTTP ${resp.statusCode})');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk
        in resp.stream.timeout(const Duration(seconds: 30))) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    final expected = end - start + 1;
    if (bytes.length != expected) {
      throw ZipFormatException(
          'Short range read: got ${bytes.length} of $expected bytes');
    }
    return bytes;
  }

  @override
  ZipEntry? find(String name) => _byName[name];

  @override
  Future<Uint8List> readEntryBytes(ZipEntry entry) async {
    if (entry.compressedSize == 0xFFFFFFFF ||
        entry.uncompressedSize == 0xFFFFFFFF) {
      throw const ZipFormatException('ZIP64 entry is not supported');
    }
    if (entry.localOffset + 30 > size) {
      throw const ZipFormatException('ZIP entry header is out of range');
    }
    final lh = await _fetchRange(
        api, itemId, ino, size, entry.localOffset, entry.localOffset + 29);
    final lb = ByteData.sublistView(lh);
    if (lb.getUint32(0, Endian.little) != 0x04034b50) {
      throw const ZipFormatException('Invalid ZIP local header');
    }
    final nameLen = lb.getUint16(26, Endian.little);
    final extraLen = lb.getUint16(28, Endian.little);
    final dataStart = entry.localOffset + 30 + nameLen + extraLen;
    if (entry.compressedSize == 0) return Uint8List(0);
    final dataEnd = dataStart + entry.compressedSize - 1;
    final packed =
        await _fetchRange(api, itemId, ino, size, dataStart, dataEnd);
    return decompressZipEntry(entry, packed);
  }

  @override
  Future<Uint8List> readBytes(String name) {
    final e = _byName[name];
    if (e == null) {
      return Future<Uint8List>.error(
          ZipFormatException('Missing entry: $name'));
    }
    return readEntryBytes(e);
  }

  @override
  void close() {}
}
