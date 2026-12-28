// Adapted from Absorb Vita's ebook_reader_screen.dart, Copyright (c) 2026
// psychomantium, MIT License - see NOTICE.md. Modified 2026-12-28 for Absorb.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_vita/flutter_vita.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/auth_provider.dart';
import '../services/api_service.dart';
import '../services/ebook_cache.dart';
import 'ebook_parser.dart';
import 'remote_zip_reader.dart';
import 'screen_dim.dart';
import 'zip_reader.dart';

/// The PS Vita reader for EPUB text and CBZ comics. Triangle turns the page
/// sideways to fill the screen; Square sets right-to-left for manga.
class VitaReaderView extends StatefulWidget {
  final String itemId;
  final String title;
  final Map<String, dynamic> ebookFile;
  final bool comic;

  const VitaReaderView({
    super.key,
    required this.itemId,
    required this.title,
    required this.ebookFile,
    required this.comic,
  });

  @override
  State<VitaReaderView> createState() => _VitaReaderViewState();
}

class _VitaReaderViewState extends State<VitaReaderView> {
  ApiService? _api;
  SharedPreferences? _prefs;
  StreamSubscription<VitaNavEvent>? _pad;
  PageController? _controller;
  ZipContent? _zip;
  List<ZipEntry> _images = const [];
  List<String> _text = const [];
  final List<int> _spines = [];
  final Map<int, Future<Uint8List>> _bytes = {};
  Timer? _saveTimer;
  late bool _comic = widget.comic;
  bool _sideways = false;
  bool _rtl = false;
  bool _moved = false;
  int _page = 0;
  String? _error;

  int get _count => _comic ? _images.length : _text.length;
  String get _rtlKey => 'vita_reader.rtl.${widget.itemId}';

  @override
  void initState() {
    super.initState();
    _api = context.read<AuthProvider>().apiService;
    _pad = VitaPad.nav().listen(_onPad);
    _load();
  }

  @override
  void deactivate() {
    _save();
    super.deactivate();
  }

  @override
  void dispose() {
    _pad?.cancel();
    _saveTimer?.cancel();
    _controller?.dispose();
    _zip?.close();
    super.dispose();
  }

  /// A saved copy first, then streaming page by page, then a full download.
  Future<ZipContent> _open() async {
    final api = _api;
    final cached = await ebookCacheFileFor(widget.itemId, widget.ebookFile);
    if (cached.existsSync() && cached.lengthSync() > 0) {
      return ZipReader.open(cached.path);
    }
    if (api == null) {
      throw const ZipFormatException('This book is not saved offline.');
    }
    final ino = widget.ebookFile['ino'] as String?;
    if (ino != null && !api.isBookOrbit) {
      try {
        return await RemoteZipReader.open(api, widget.itemId, ino);
      } catch (e) {
        debugPrint('[VitaReader] streaming failed, downloading: $e');
      }
    }
    final file = await fetchEbookToCache(
        api, widget.itemId, widget.ebookFile, widget.title);
    return ZipReader.open(file.path);
  }

  Future<void> _load() async {
    try {
      final zip = await _open();
      if (!mounted) return zip.close();
      _zip = zip;
      if (!_comic) _text = await extractEpubPages(zip, _spines);
      // A scanned book has pictures and no text: show it as a comic.
      if (_comic || _text.isEmpty) {
        _images = comicPages(zip);
        _comic = true;
      }
      if (_count == 0) {
        throw const ZipFormatException('No readable pages in this book.');
      }

      _prefs = await SharedPreferences.getInstance();
      Map<String, dynamic>? saved;
      try {
        saved = await _api?.getEbookPosition(widget.itemId);
      } catch (_) {
        // Offline: start at the beginning.
      }
      if (!mounted) return;

      final location = '${saved?['ebookLocation']}';
      final progress = (saved?['ebookProgress'] as num?)?.toDouble() ?? 0;
      var page = (progress * _count).floor();
      if (_comic) {
        final number = int.tryParse(location);
        if (number != null) page = number - 1;
      } else {
        // Stay inside the chapter the server names, whatever the estimate.
        final step = RegExp(r'epubcfi\(/6/(\d+)').firstMatch(location);
        if (step != null) {
          final spine = int.parse(step.group(1)!) ~/ 2 - 1;
          final first = _spines.indexOf(spine);
          if (first >= 0) page = page.clamp(first, _spines.lastIndexOf(spine));
        }
      }
      setState(() {
        _page = page.clamp(0, _count - 1);
        _rtl = _prefs?.getBool(_rtlKey) ?? false;
        _sideways = _prefs?.getBool('vita_reader.sideways') ?? false;
        _controller = PageController(initialPage: _page);
      });
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not open this book.\n$e');
    }
  }

  void _save() {
    if (!_moved || _count == 0) return;
    _moved = false;
    unawaited(_api?.updateEbookProgress(
          widget.itemId,
          ebookLocation: _comic
              ? '${_page + 1}'
              : 'epubcfi(/6/${(_spines[_page] + 1) * 2}!/4)',
          ebookProgress: (_page + 1) / _count,
        ) ??
        Future.value(false));
  }

  void _onPageChanged(int page) {
    setState(() => _page = page);
    _bytes.removeWhere((i, _) => (i - page).abs() > 1);
    _moved = true;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 3), _save);
    if (_comic) {
      for (final i in [page + 1, page - 1]) {
        if (i >= 0 && i < _count) _read(i);
      }
    }
  }

  Future<Uint8List> _read(int i) {
    return _bytes.putIfAbsent(i, () {
      final read = _zip!.readEntryBytes(_images[i]);
      // A failed read is forgotten, so turning back tries again.
      read.then<void>((_) {}, onError: (Object _) {
        _bytes.remove(i);
      });
      return read;
    });
  }

  void _step(int delta) {
    final next = _page + delta;
    if (_controller?.hasClients != true || next < 0 || next >= _count) return;
    _controller!.jumpToPage(next);
  }

  void _onPad(VitaNavEvent e) {
    if (!mounted || VitaScreenDim.dimmed) return;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    bool down(int buttons) => e.pressed & buttons != 0;
    final forward = _rtl ? VitaButtons.left : VitaButtons.right;
    final back = _rtl ? VitaButtons.right : VitaButtons.left;
    if (down(forward | VitaButtons.r | VitaButtons.down)) _step(1);
    if (down(back | VitaButtons.l | VitaButtons.up)) _step(-1);
    if (down(VitaButtons.triangle)) _toggleSideways();
    if (down(VitaButtons.square) && _comic) _toggleRtl();
  }

  void _toggleSideways() {
    setState(() => _sideways = !_sideways);
    _prefs?.setBool('vita_reader.sideways', _sideways);
  }

  void _toggleRtl() {
    setState(() => _rtl = !_rtl);
    _prefs?.setBool(_rtlKey, _rtl);
  }

  Widget _buildPage(int i) {
    final Widget page;
    if (_comic) {
      page = FutureBuilder<Uint8List>(
        future: _read(i),
        builder: (context, snap) {
          if (snap.hasError) {
            return Center(child: Text('Could not read page: ${snap.error}'));
          }
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          // Decoded near screen size to save time and memory.
          return Image.memory(snap.data!,
              width: double.infinity,
              height: double.infinity,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              cacheHeight: _sideways ? 800 : 560);
        },
      );
    } else {
      page = SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(40, 16, 40, 24),
        child: SizedBox(
          width: double.infinity,
          child: Text(_text[i],
              style: const TextStyle(fontSize: 20, height: 1.45)),
        ),
      );
    }
    // Turned a quarter, a page uses the screen's long side: hold the Vita
    // upright to read it.
    return _sideways ? RotatedBox(quarterTurns: 1, child: page) : page;
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    // No focus in here: the D-pad turns pages, and Circle still goes back.
    return ExcludeFocus(
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            controller == null
                ? widget.title
                : '${widget.title}  •  ${_page + 1} / $_count',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          actions: [
            IconButton(
              tooltip: 'Turn page sideways',
              icon: const Icon(Icons.screen_rotation),
              onPressed: _toggleSideways,
            ),
            if (_comic)
              TextButton(
                  onPressed: _toggleRtl, child: Text(_rtl ? 'RTL' : 'LTR')),
          ],
        ),
        body: controller == null
            ? Center(
                child: _error == null
                    ? const CircularProgressIndicator()
                    : Text(_error!, textAlign: TextAlign.center),
              )
            : PageView.builder(
                controller: controller,
                reverse: _rtl,
                itemCount: _count,
                onPageChanged: _onPageChanged,
                itemBuilder: (_, i) => _buildPage(i),
              ),
      ),
    );
  }
}
