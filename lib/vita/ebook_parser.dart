// From Absorb Vita, Copyright (c) 2026 psychomantium, MIT License.
// https://github.com/psychomantium/absorb-vita - see NOTICE.md.
// Modified 2026-12-28: reports the spine item of each page.

import 'dart:convert';

import 'zip_reader.dart';

/// Pure-Dart parsing helpers for CBZ/ZIP comics and EPUB books.

/// Image entries of a CBZ/ZIP archive in natural page order, ignoring
/// metadata/AppleDouble files and non-image files.
List<ZipEntry> comicPages(ZipContent zip) {
  final images = zip.entries
      .where((e) => !e.isDirectory && isComicImageEntry(e))
      .toList()
    ..sort((a, b) => naturalCompare(a.name, b.name));
  return images;
}

bool isComicImageEntry(ZipEntry e) {
  final name = e.name.replaceAll('\\', '/');
  if (name.startsWith('__MACOSX/') ||
      name.contains('/__MACOSX/') ||
      name.split('/').any((part) => part.startsWith('._'))) {
    return false;
  }
  const exts = {'jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp'};
  return exts.contains(e.extension);
}

int naturalCompare(String a, String b) {
  final ra = RegExp(r'\d+|\D+')
      .allMatches(a.toLowerCase())
      .map((m) => m.group(0)!)
      .toList();
  final rb = RegExp(r'\d+|\D+')
      .allMatches(b.toLowerCase())
      .map((m) => m.group(0)!)
      .toList();
  final n = ra.length < rb.length ? ra.length : rb.length;
  for (var i = 0; i < n; i++) {
    final x = ra[i];
    final y = rb[i];
    final dx = x.codeUnitAt(0) >= 48 && x.codeUnitAt(0) <= 57;
    final dy = y.codeUnitAt(0) >= 48 && y.codeUnitAt(0) <= 57;
    int c;
    if (dx && dy) {
      final xi = int.tryParse(x);
      final yi = int.tryParse(y);
      c = (xi != null && yi != null) ? xi.compareTo(yi) : x.compareTo(y);
    } else {
      c = x.compareTo(y);
    }
    if (c != 0) return c;
  }
  return ra.length.compareTo(rb.length);
}

String _normPath(String p) {
  final out = <String>[];
  for (final raw in p.replaceAll('\\', '/').split('/')) {
    if (raw.isEmpty || raw == '.') continue;
    if (raw == '..') {
      if (out.isNotEmpty) out.removeLast();
    } else {
      out.add(raw);
    }
  }
  return out.join('/');
}

String _resolveHref(String baseFile, String href) {
  var h = href.split('#').first;
  try {
    h = Uri.decodeFull(h);
  } catch (_) {}
  h = h.replaceAll('\\', '/');
  if (h.startsWith('/')) return _normPath(h);
  final slash = baseFile.lastIndexOf('/');
  final dir = slash >= 0 ? baseFile.substring(0, slash + 1) : '';
  return _normPath('$dir$h');
}

String? _attr(String tag, String name) {
  final m = RegExp('$name' r'''\s*=\s*["']([^"']*)["']''', caseSensitive: false)
      .firstMatch(tag);
  return m?.group(1);
}

String _decodeEntities(String s) {
  s = s.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
    final v = int.tryParse(m.group(1)!, radix: 16);
    return v == null ? m.group(0)! : String.fromCharCode(v);
  });
  s = s.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
    final v = int.tryParse(m.group(1)!);
    return v == null ? m.group(0)! : String.fromCharCode(v);
  });
  const named = {
    'amp': '&',
    'lt': '<',
    'gt': '>',
    'quot': '"',
    'apos': "'",
    'nbsp': ' ',
    'mdash': '—',
    'ndash': '–',
    'hellip': '…',
    'lsquo': '‘',
    'rsquo': '’',
    'ldquo': '“',
    'rdquo': '”',
    'copy': '©',
  };
  named.forEach((k, v) => s = s.replaceAll('&$k;', v));
  return s;
}

String _htmlToText(String html) {
  var s = html;
  s = s.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), ' ');
  s = s.replaceAll(
      RegExp(r'<(script|style|head)\b[^>]*>.*?</\1>',
          caseSensitive: false, dotAll: true),
      ' ');
  s = s.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
  s = s.replaceAll(
      RegExp(r'</(p|div|h[1-6]|li|tr|section|article|blockquote)>',
          caseSensitive: false),
      '\n');
  s = s.replaceAll(RegExp(r'<li\b[^>]*>', caseSensitive: false), '\n• ');
  s = s.replaceAll(RegExp(r'<[^>]+>'), '');
  s = _decodeEntities(s);
  s = s.replaceAll('\r', '');
  s = s.replaceAll(RegExp(r'[ \t]+'), ' ');
  s = s.replaceAll(RegExp(r'\n[ \t]+'), '\n');
  s = s.replaceAll(RegExp(r'\n{3,}'), '\n\n');
  return s.trim();
}

List<String> _paginate(String text, int maxChars) {
  final pages = <String>[];
  final buf = StringBuffer();
  void flush() {
    final s = buf.toString().trim();
    if (s.isNotEmpty) pages.add(s);
    buf.clear();
  }

  for (final raw in text.split('\n')) {
    var remaining = raw.trimRight();
    if (remaining.trim().isEmpty) {
      if (buf.isNotEmpty && buf.length + 1 <= maxChars) buf.write('\n');
      continue;
    }
    while (remaining.isNotEmpty) {
      final room = maxChars - buf.length;
      if (room < 40) flush();
      final avail = maxChars - buf.length;
      if (remaining.length <= avail) {
        buf.writeln(remaining);
        remaining = '';
      } else {
        var cut = remaining.lastIndexOf(' ', avail);
        if (cut < avail ~/ 2) cut = avail;
        buf.writeln(remaining.substring(0, cut));
        remaining = remaining.substring(cut).trimLeft();
        flush();
      }
    }
    if (buf.isNotEmpty && buf.length + 1 < maxChars) buf.write('\n');
  }
  flush();
  return pages;
}

Future<List<String>> extractEpubPages(ZipContent zip,
    [List<int>? spines]) async {
  Future<String?> readText(String path) async {
    try {
      return utf8.decode(await zip.readBytes(path), allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  var opfPath = '';
  final containerText = await readText('META-INF/container.xml');
  if (containerText != null) {
    final m =
        RegExp(r'''full-path\s*=\s*["']([^"']+)["']''', caseSensitive: false)
            .firstMatch(containerText);
    if (m != null) opfPath = _normPath(m.group(1)!);
  }
  if (opfPath.isEmpty) {
    for (final e in zip.entries) {
      if (e.extension == 'opf') {
        opfPath = e.name;
        break;
      }
    }
  }
  final opf = opfPath.isEmpty ? null : await readText(opfPath);
  final hrefs = <String>[];
  if (opf != null) {
    final manifest = <String, String>{};
    final manifestTypes = <String, String>{};
    for (final m
        in RegExp(r'<item\b[^>]*>', caseSensitive: false).allMatches(opf)) {
      final tag = m.group(0)!;
      final id = _attr(tag, 'id');
      final href = _attr(tag, 'href');
      if (id == null || href == null) continue;
      manifest[id] = _resolveHref(opfPath, href);
      manifestTypes[id] = _attr(tag, 'media-type') ?? '';
    }
    for (final m
        in RegExp(r'<itemref\b[^>]*>', caseSensitive: false).allMatches(opf)) {
      final idref = _attr(m.group(0)!, 'idref');
      if (idref == null) continue;
      final href = manifest[idref];
      if (href != null) hrefs.add(href);
    }
    if (hrefs.isEmpty) {
      final all = manifest.entries
          .where((e) =>
              manifestTypes[e.key]!.contains('html') ||
              e.value.toLowerCase().endsWith('.xhtml') ||
              e.value.toLowerCase().endsWith('.html'))
          .map((e) => e.value)
          .toList()
        ..sort();
      hrefs.addAll(all);
    }
  }
  if (hrefs.isEmpty) {
    for (final e in zip.entries) {
      final lower = e.name.toLowerCase();
      if (lower.endsWith('.xhtml') || lower.endsWith('.html')) {
        hrefs.add(e.name);
      }
    }
    hrefs.sort();
  }

  final pages = <String>[];
  for (var spine = 0; spine < hrefs.length; spine++) {
    final href = hrefs[spine];
    final entry = zip.find(href);
    if (entry == null) continue;
    String html;
    try {
      html = utf8.decode(await zip.readEntryBytes(entry), allowMalformed: true);
    } catch (_) {
      continue;
    }
    final text = _htmlToText(html);
    if (text.isEmpty) continue;
    final added = _paginate(text, 1150);
    pages.addAll(added);
    spines?.addAll(List.filled(added.length, spine));
  }
  return pages;
}
