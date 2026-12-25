import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:pdfx/pdfx.dart' as pdfx;

import '../db/book_database.dart';
import '../models/book_models.dart';

/// Просмотр PDF в исходном виде: страницы рендерятся как изображения,
/// поэтому сохраняются колонки, чертежи, таблицы и формулы.
class PdfReaderScreen extends StatefulWidget {
  final Book book;

  const PdfReaderScreen({super.key, required this.book});

  @override
  State<PdfReaderScreen> createState() => _PdfReaderScreenState();
}

class _PdfReaderScreenState extends State<PdfReaderScreen>
    with WidgetsBindingObserver {
  static const _bg = Color(0xFF0B0A09);
  static const _text = Color(0xFFF3ECE4);
  static const _muted = Color(0xFFA89E93);
  static const _accent = Color(0xFFD98A3C);

  pdfx.PdfDocument? _document;
  PageController? _controller;
  bool _loading = true;
  String? _error;
  int _pageCount = 0;
  int _currentPage = 0;
  bool _showControls = true;

  // Небольшой кэш отрендеренных страниц (байты PNG).
  final Map<int, Uint8List> _cache = {};
  final List<int> _cacheOrder = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller = PageController();
    _init();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller?.dispose();
    _document?.close();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_showControls) {
      _applySystemBars(visible: false);
    }
  }

  void _applySystemBars({required bool visible}) {
    SystemChrome.setEnabledSystemUIMode(
      visible ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky,
    );
  }

  void _toggleControls() {
    final show = !_showControls;
    setState(() => _showControls = show);
    _applySystemBars(visible: show);
  }

  Future<void> _init() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final path = p.join(
        docs.path,
        'originals',
        '${widget.book.id}.pdf',
      );
      final doc = await pdfx.PdfDocument.openFile(path);
      if (!mounted) {
        await doc.close();
        return;
      }
      final start = widget.book.lastPageIndex
          .clamp(0, doc.pagesCount > 0 ? doc.pagesCount - 1 : 0)
          .toInt();
      setState(() {
        _document = doc;
        _pageCount = doc.pagesCount;
        _currentPage = start;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controller!.hasClients && start > 0) {
          _controller!.jumpToPage(start);
        }
        setState(() => _loading = false);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Не удалось открыть PDF: $e';
        _loading = false;
      });
    }
  }

  void _remember(int index, Uint8List bytes) {
    _cache[index] = bytes;
    _cacheOrder.remove(index);
    _cacheOrder.add(index);
    while (_cacheOrder.length > 5) {
      final old = _cacheOrder.removeAt(0);
      _cache.remove(old);
    }
  }

  Future<Uint8List?> _loadPage(int index) async {
    final cached = _cache[index];
    if (cached != null) return cached;
    final doc = _document;
    if (doc == null) return null;
    try {
      final page = await doc.getPage(index + 1);
      final aspect = page.width > 0 ? page.height / page.width : 1.414;
      final dpr = MediaQuery.maybeOf(context)?.devicePixelRatio ?? 2.0;
      final targetW = (MediaQuery.maybeOf(context)?.size.width ??
              (page.width > 0 ? page.width : 800)) *
          dpr *
          1.4;
      final renderW = targetW.clamp(900.0, 2200.0);
      final image = await page.render(
        width: renderW,
        height: renderW * aspect,
        format: pdfx.PdfPageImageFormat.jpeg,
        quality: 92,
        backgroundColor: '#FFFFFF',
      );
      await page.close();
      final bytes = image?.bytes;
      if (bytes != null) _remember(index, bytes);
      return bytes;
    } catch (_) {
      return null;
    }
  }

  void _onPageChanged(int index) {
    setState(() => _currentPage = index);
    BookDatabase.instance.updateBookReadingProgress(
      bookId: widget.book.id,
      chapterIndex: 0,
      pageIndex: index,
      scrollOffset: 0,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _bg,
      appBar: !_showControls
          ? null
          : AppBar(
        backgroundColor: _bg,
        foregroundColor: _text,
        elevation: 0,
        title: Text(
          widget.book.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 16),
        ),
        actions: [
          if (_pageCount > 0)
            Padding(
              padding: const EdgeInsets.only(right: 14),
              child: Center(
                child: Text(
                  '${_currentPage + 1} / $_pageCount',
                  style: const TextStyle(color: _accent, fontSize: 13),
                ),
              ),
            ),
        ],
      ),
      body: Padding(
        padding: _showControls
            ? EdgeInsets.zero
            : EdgeInsets.only(
                top: MediaQuery.viewPaddingOf(context).top,
                bottom: MediaQuery.viewPaddingOf(context).bottom,
              ),
        child: _loading
          ? const Center(child: CircularProgressIndicator(color: _accent))
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: _text),
                    ),
                  ),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final viewport = Size(
                      constraints.maxWidth,
                      constraints.maxHeight,
                    );
                    return PhotoViewGallery.builder(
                      itemCount: _pageCount,
                      pageController: _controller,
                      backgroundDecoration:
                          const BoxDecoration(color: _bg),
                      scrollPhysics: const PageScrollPhysics(),
                      onPageChanged: _onPageChanged,
                      builder: (context, index) {
                        return PhotoViewGalleryPageOptions.customChild(
                          child: SizedBox(
                            width: viewport.width,
                            height: viewport.height,
                            child: _PdfPageView(
                              key: ValueKey('pdf_page_$index'),
                              index: index,
                              loadPage: _loadPage,
                            ),
                          ),
                          childSize: viewport,
                          minScale: PhotoViewComputedScale.contained,
                          initialScale: PhotoViewComputedScale.contained,
                          maxScale: PhotoViewComputedScale.covered * 4.0,
                          onTapUp: (context, details, value) =>
                              _toggleControls(),
                        );
                      },
                    );
                  },
                ),
      ),
    );
  }
}

class _PdfPageView extends StatefulWidget {
  final int index;
  final Future<Uint8List?> Function(int index) loadPage;

  const _PdfPageView({
    super.key,
    required this.index,
    required this.loadPage,
  });

  @override
  State<_PdfPageView> createState() => _PdfPageViewState();
}

class _PdfPageViewState extends State<_PdfPageView> {
  late Future<Uint8List?> _future;

  @override
  void initState() {
    super.initState();
    _future = widget.loadPage(widget.index);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(
            child: CircularProgressIndicator(
              color: _PdfReaderScreenState._accent,
            ),
          );
        }
        final bytes = snapshot.data;
        if (bytes == null) {
          return const Center(
            child: Text(
              'Не удалось отобразить страницу',
              style: TextStyle(color: _PdfReaderScreenState._muted),
            ),
          );
        }
        return Container(
          color: Colors.white,
          child: Image.memory(
            bytes,
            fit: BoxFit.contain,
            width: double.infinity,
            height: double.infinity,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
          ),
        );
      },
    );
  }
}
