import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../db/book_database.dart';
import '../models/book_models.dart';
import '../models/comic_models.dart';
import '../services/comic_translation_queue.dart';
import '../services/comic_translation_service.dart';
import '../services/settings_service.dart';
import '../services/translator_service.dart';

class ComicReaderScreen extends StatefulWidget {
  final Book book;
  final TranslatorService translatorService;
  final TranslatorSettings initialSettings;

  const ComicReaderScreen({
    super.key,
    required this.book,
    required this.translatorService,
    required this.initialSettings,
  });

  @override
  State<ComicReaderScreen> createState() => _ComicReaderScreenState();
}

class _ComicReaderScreenState extends State<ComicReaderScreen>
    with WidgetsBindingObserver {
  static const _bg = Color(0xFF0B0A09);
  static const _surface = Color(0xFF1C1815);
  static const _accent = Color(0xFFD98A3C);
  static const _text = Color(0xFFF3ECE4);
  static const _muted = Color(0xFFA89E93);

  List<ComicPage> _pages = [];
  List<Chapter> _chapters = [];
  bool _loading = true;
  String? _loadError;

  int _currentPageIndex = 0;
  bool _showControls = true;
  bool _spreadActive = false;
  bool _isZoomed = false;
  double _lastViewportWidth = 0;
  double? _sliderValue;

  // Настройки читалки
  bool _spreadEnabled = true;
  bool _rtl = false;
  bool _verticalMode = false;
  bool _translationVisible = true;
  bool _autoTranslate = true;
  String _ocrScriptLabel =
      'Латиница (EN, RU, EU)';

  final GlobalKey _canvasKey = GlobalKey();
  PageController? _galleryController;
  final ScrollController _verticalController = ScrollController();
  List<List<ComicPage>> _spreads = [];

  // Перевод
  final Set<int> _translatingPages = {};
  final Set<int> _noTextPages = {};
  final Set<int> _autoFailedPages = {};
  final Map<int, String> _pageStatus = {};
  bool _autoErrorShown = false;
  int? _queueStreamPage;
  bool _queueWasActiveForBook = false;
  OverlayEntry? _bubbleEntry;

  ComicTranslationQueue get _queue => ComicTranslationQueue.instance;
  ComicQueueState get _queueState => _queue.state;
  bool get _batchRunning =>
      _queueState.isRunning && _queueState.activeBookId == widget.book.id;

  // Прогресс и статистика
  Timer? _saveDebounce;
  Timer? _readingTimer;
  DateTime _lastReadingTick = DateTime.now();
  bool _sessionActive = true;
  int _pendingSeconds = 0;
  int _pendingPages = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _galleryController = PageController();
    _queue.addListener(_onQueueChanged);
    _queue.addPageListener(_onQueuePageDone);
    _init();
  }

  @override
  void dispose() {
    _queue.removeListener(_onQueueChanged);
    _queue.removePageListener(_onQueuePageDone);
    WidgetsBinding.instance.removeObserver(this);
    _readingTimer?.cancel();
    _onReadingTick(flushNow: true);
    _saveDebounce?.cancel();
    _saveProgressNow();
    BookDatabase.instance.createAutoBackup(force: true);
    _removeBubbleOverlay();
    _galleryController?.dispose();
    _verticalController.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    _spreadEnabled = prefs.getBool('comic_spread') ?? true;
    _rtl = prefs.getBool('comic_rtl') ?? false;
    _verticalMode = prefs.getBool('comic_vertical') ?? false;
    _translationVisible = prefs.getBool('comic_show_translation') ?? true;
    _autoTranslate = prefs.getBool('comic_auto_translate') ?? true;
    final savedScript = prefs.getString('comic_ocr_script');
    if (savedScript != null &&
        ComicPageTranslator.scriptLabels.containsKey(savedScript)) {
      _ocrScriptLabel = savedScript;
    }

    try {
      final pages = await BookDatabase.instance.getComicPages(widget.book.id);
      final chapters =
          await BookDatabase.instance.getChapters(widget.book.id);
      if (!mounted) return;
      final start = pages.isEmpty
          ? 0
          : widget.book.lastPageIndex.clamp(0, pages.length - 1).toInt();
      setState(() {
        _pages = pages;
        _chapters = chapters;
        _currentPageIndex = start;
        _spreads = _buildSpreads(false);
        _loading = false;
      });
      _syncGalleryToCurrent();
      _lastReadingTick = DateTime.now();
      _readingTimer = Timer.periodic(
        const Duration(seconds: 10),
        (_) => _onReadingTick(),
      );
      if (_verticalMode) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _jumpVerticalToCurrent(animate: false);
        });
      }
      _maybeAutoTranslateCurrent();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = e.toString();
        _loading = false;
      });
    }
  }

  // ---------------------------------------------------------------------------
  // Жизненный цикл, прогресс, статистика
  // ---------------------------------------------------------------------------

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _sessionActive = true;
      _lastReadingTick = DateTime.now();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _sessionActive = false;
      _onReadingTick(flushNow: true);
      _saveDebounce?.cancel();
      _saveProgressNow();
      BookDatabase.instance.createAutoBackup(force: true);
    }
  }

  void _onReadingTick({bool flushNow = false}) {
    final now = DateTime.now();
    if (_sessionActive) {
      var elapsed = now.difference(_lastReadingTick).inSeconds;
      if (elapsed < 0) elapsed = 0;
      if (elapsed > 30) elapsed = 30;
      _pendingSeconds += elapsed;
    }
    _lastReadingTick = now;
    if (flushNow || _pendingSeconds >= 30 || _pendingPages >= 3) {
      _flushStats();
    }
  }

  void _flushStats() {
    final seconds = _pendingSeconds;
    final pages = _pendingPages;
    if (seconds <= 0 && pages <= 0) return;
    _pendingSeconds = 0;
    _pendingPages = 0;
    BookDatabase.instance.addReadingActivity(
      bookId: widget.book.id,
      seconds: seconds,
      pages: pages,
    );
  }

  void _scheduleSave() {
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 350), () {
      _saveProgressNow();
    });
  }

  Future<void> _saveProgressNow() async {
    if (_pages.isEmpty) return;
    final idx = _currentPageIndex.clamp(0, _pages.length - 1);
    final p = _pages[idx];
    await BookDatabase.instance.updateBookReadingProgress(
      bookId: widget.book.id,
      chapterIndex: p.chapterIndex,
      pageIndex: p.pageIndex,
      scrollOffset: 0,
      paragraphFraction: 0,
    );
  }

  // ---------------------------------------------------------------------------
  // Настройки-предпочтения
  // ---------------------------------------------------------------------------

  Future<void> _savePrefBool(String key, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  }

  Future<void> _savePrefString(String key, String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, value);
  }

  // ---------------------------------------------------------------------------
  // Страницы, развороты, навигация
  // ---------------------------------------------------------------------------

  double _aspectOf(ComicPage page) {
    if (page.width > 0 && page.height > 0) {
      return (page.width / page.height).clamp(0.15, 4.0);
    }
    return 0.68;
  }

  List<List<ComicPage>> _buildSpreads(bool spread) {
    if (_pages.isEmpty) return [];
    if (!spread) {
      return _pages.map((p) => [p]).toList();
    }
    final result = <List<ComicPage>>[];
    int i = 0;
    if (_pages.length > 1) {
      result.add([_pages[0]]);
      i = 1;
    }
    while (i < _pages.length) {
      if (i + 1 < _pages.length) {
        result.add([_pages[i], _pages[i + 1]]);
        i += 2;
      } else {
        result.add([_pages[i]]);
        i++;
      }
    }
    return result;
  }

  int _galleryIndexForPage(int pageIndex) {
    for (int i = 0; i < _spreads.length; i++) {
      if (_spreads[i].any((p) => p.pageIndex == pageIndex)) return i;
    }
    return 0;
  }

  void _syncGalleryLayout(bool spreadActive) {
    if (_spreadActive == spreadActive) return;
    setState(() {
      _spreadActive = spreadActive;
      _spreads = _buildSpreads(spreadActive && !_verticalMode);
    });
    _syncGalleryToCurrent();
  }

  void _syncGalleryToCurrent() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _verticalMode) return;
      final ctrl = _galleryController;
      if (ctrl == null || !ctrl.hasClients) return;
      final target = _galleryIndexForPage(_currentPageIndex);
      final current = ctrl.page?.round() ?? 0;
      if (current != target) ctrl.jumpToPage(target);
    });
  }

  void _setCurrentPage(int index, {bool countPage = true}) {
    if (_pages.isEmpty) return;
    final clamped = index.clamp(0, _pages.length - 1).toInt();
    if (clamped == _currentPageIndex) return;
    setState(() {
      _currentPageIndex = clamped;
    });
    if (countPage) _pendingPages++;
    _scheduleSave();
    _maybeAutoTranslateCurrent();
  }

  double _verticalHeightForPage(int index, double width) {
    return width / _aspectOf(_pages[index]);
  }

  double _verticalOffsetForPage(int index, double width) {
    double offset = 0;
    for (int i = 0; i < index && i < _pages.length; i++) {
      offset += _verticalHeightForPage(i, width);
    }
    return offset;
  }

  void _jumpVerticalToCurrent({bool animate = false}) {
    if (_pages.isEmpty || !_verticalController.hasClients) return;
    final width =
        _lastViewportWidth > 0 ? _lastViewportWidth : 360.0;
    final target = _verticalOffsetForPage(_currentPageIndex, width);
    final max = _verticalController.position.maxScrollExtent;
    final clamped = target.clamp(0.0, max);
    if (animate) {
      _verticalController.animateTo(
        clamped,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    } else {
      _verticalController.jumpTo(clamped);
    }
  }

  void _jumpToPage(int index) {
    if (_pages.isEmpty) return;
    final target = index.clamp(0, _pages.length - 1).toInt();
    if (_verticalMode) {
      _setCurrentPage(target);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _jumpVerticalToCurrent(animate: true);
      });
      return;
    }
    final gIdx = _galleryIndexForPage(target);
    final ctrl = _galleryController;
    if (ctrl != null && ctrl.hasClients) {
      ctrl.animateToPage(
        gIdx,
        duration: const Duration(milliseconds: 340),
        curve: Curves.easeInOutCubic,
      );
      final spreadPage = (_spreads.isNotEmpty && gIdx < _spreads.length)
          ? _spreads[gIdx].first.pageIndex
          : target;
      _setCurrentPage(spreadPage);
    } else {
      _setCurrentPage(target);
    }
  }

  void _goNext() {
    if (_verticalMode) {
      if (!_verticalController.hasClients) return;
      final pos = _verticalController.position;
      _verticalController.animateTo(
        (pos.pixels + pos.viewportDimension * 0.85)
            .clamp(0.0, pos.maxScrollExtent),
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
      return;
    }
    final ctrl = _galleryController;
    if (ctrl == null || !ctrl.hasClients) return;
    final gIdx = _galleryIndexForPage(_currentPageIndex);
    if (gIdx + 1 < _spreads.length) {
      _goToGalleryIndex(gIdx + 1);
    }
  }

  void _goPrev() {
    if (_verticalMode) {
      if (!_verticalController.hasClients) return;
      final pos = _verticalController.position;
      _verticalController.animateTo(
        (pos.pixels - pos.viewportDimension * 0.85)
            .clamp(0.0, pos.maxScrollExtent),
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
      return;
    }
    final gIdx = _galleryIndexForPage(_currentPageIndex);
    if (gIdx > 0) {
      _goToGalleryIndex(gIdx - 1);
    }
  }

  void _goToGalleryIndex(int gIdx) {
    final ctrl = _galleryController;
    if (ctrl == null || !ctrl.hasClients) return;
    if (_spreads.isEmpty || gIdx < 0 || gIdx >= _spreads.length) return;
    ctrl.animateToPage(
      gIdx,
      duration: const Duration(milliseconds: 340),
      curve: Curves.easeInOutCubic,
    );
    _setCurrentPage(_spreads[gIdx].first.pageIndex);
  }

  void _handleTap(Offset localPosition, double width) {
    final dx = localPosition.dx;
    if (dx < width * 0.22) {
      if (_rtl) {
        _goNext();
      } else {
        _goPrev();
      }
    } else if (dx > width * 0.78) {
      if (_rtl) {
        _goPrev();
      } else {
        _goNext();
      }
    } else {
      _toggleControls();
    }
  }

  void _toggleControls() {
    setState(() => _showControls = !_showControls);
    if (_showControls) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 2),
        content: Text(message),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Перевод страниц
  // ---------------------------------------------------------------------------

  TextRecognitionScript get _ocrScript =>
      ComicPageTranslator.scriptLabels[_ocrScriptLabel] ??
      TextRecognitionScript.latin;

  List<int> _chapterPageIndices(int chapterIndex) {
    final result = <int>[];
    for (int i = 0; i < _pages.length; i++) {
      if (_pages[i].chapterIndex == chapterIndex) result.add(i);
    }
    return result;
  }

  Future<void> _translatePage(int pageIndex, {bool silent = false}) async {
    if (pageIndex < 0 || pageIndex >= _pages.length) return;
    final page = _pages[pageIndex];
    final pageId = page.id;
    if (pageId == null || _translatingPages.contains(pageIndex)) return;
    setState(() {
      _translatingPages.add(pageIndex);
      _pageStatus[pageIndex] = 'Распознаём текст...';
    });
    try {
      final regions = await ComicPageTranslator.instance.processPage(
        page: page,
        translator: widget.translatorService,
        targetLanguage: widget.initialSettings.targetLanguage,
        script: _ocrScript,
        onStatus: (status) {
          if (!mounted) return;
          setState(() => _pageStatus[pageIndex] = status);
        },
      );
      if (regions.isEmpty) {
        _noTextPages.add(pageIndex);
      }
      final json = ComicTextRegion.encodeList(regions);
      await BookDatabase.instance.updateComicPageRegions(
        pageId: pageId,
        regionsJson: json,
      );
      if (!mounted) return;
      setState(() {
        _pages[pageIndex] = page.copyWith(
          regionsJson: json,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
        _translatingPages.remove(pageIndex);
        _pageStatus.remove(pageIndex);
        _autoFailedPages.remove(pageIndex);
      });
      if (regions.isEmpty && !silent) {
        _showSnack('На странице не распознан текст');
      }
      await _refreshChapterStatus(page.chapterIndex);
    } catch (e) {
      if (!mounted) return;
      _autoFailedPages.add(pageIndex);
      setState(() {
        _translatingPages.remove(pageIndex);
        _pageStatus.remove(pageIndex);
      });
      final message = e.toString().replaceFirst('Exception: ', '');
      if (!silent) {
        _showSnack('Ошибка перевода: $message');
      } else if (!_autoErrorShown) {
        _autoErrorShown = true;
        _showSnack('Автоперевод: $message');
      }
    }
  }

  Future<void> _refreshChapterStatus(int chapterIndex) async {
    final indices = _chapterPageIndices(chapterIndex);
    if (indices.isEmpty) return;
    final translated = indices.where((i) => _pages[i].isTranslated).length;
    final status = translated == 0
        ? ChapterStatus.pending
        : (translated == indices.length
            ? ChapterStatus.completed
            : ChapterStatus.partial);
    await BookDatabase.instance
        .updateChapterStatus(widget.book.id, chapterIndex, status);
  }

  void _onQueueChanged() {
    final qs = _queueState;
    final activeForBook = qs.isRunning && qs.activeBookId == widget.book.id;
    final pageIdx =
        activeForBook && qs.activePageIndex >= 0 ? qs.activePageIndex : null;
    final finishedNow = _queueWasActiveForBook && !activeForBook;
    if (mounted) {
      setState(() {
        if (_queueStreamPage != null && _queueStreamPage != pageIdx) {
          _translatingPages.remove(_queueStreamPage);
          _pageStatus.remove(_queueStreamPage);
          _queueStreamPage = null;
        }
        if (pageIdx != null && pageIdx < _pages.length) {
          _translatingPages.add(pageIdx);
          _pageStatus[pageIdx] = qs.stage;
          _queueStreamPage = pageIdx;
        }
      });
    }
    _queueWasActiveForBook = activeForBook;
    if (finishedNow) {
      unawaited(_onQueueFinishedForBook());
    }
  }

  Future<void> _onQueueFinishedForBook() async {
    final errors = await _queue.errorCount(widget.book.id);
    final pending = await _queue.pendingCount(widget.book.id);
    final queueError = _queueState.errorMessage;
    try {
      final pages = await BookDatabase.instance.getComicPages(widget.book.id);
      final chapters =
          await BookDatabase.instance.getChapters(widget.book.id);
      if (!mounted) return;
      setState(() {
        _pages = pages;
        _chapters = chapters;
        _translatingPages.clear();
        _pageStatus.clear();
        _queueStreamPage = null;
      });
    } catch (_) {}
    if (!mounted) return;
    if (pending > 0) {
      _showSnack('Перевод приостановлен, осталось страниц: $pending');
    } else if (errors > 0) {
      _showSnack('Перевод завершён, страниц с ошибками: $errors');
    } else if (queueError.isNotEmpty && _queueState.sessionDone == 0) {
      _showSnack('Перевод остановлен: $queueError');
    } else {
      _showSnack('Перевод завершён');
    }
  }

  Future<void> _onQueuePageDone(String bookId, int pageId) async {
    if (bookId != widget.book.id) return;
    try {
      final page = await BookDatabase.instance.getComicPageById(pageId);
      if (page == null || !mounted) return;
      final idx = _pages.indexWhere((p) => p.id == pageId);
      if (idx < 0) return;
      setState(() {
        _pages[idx] = page;
        _autoFailedPages.remove(idx);
        if (page.regions.isEmpty) {
          _noTextPages.add(idx);
        } else {
          _noTextPages.remove(idx);
        }
      });
    } catch (_) {}
  }

  void _maybeAutoTranslateCurrent() {
    if (!_autoTranslate ||
        !_translationVisible ||
        _batchRunning ||
        _queue.isRunning) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_autoTranslate ||
          !_translationVisible ||
          _batchRunning ||
          _queue.isRunning) {
        return;
      }
      final idx = _currentPageIndex;
      if (idx < 0 || idx >= _pages.length) return;
      final page = _pages[idx];
      if (page.isTranslated ||
          _translatingPages.contains(idx) ||
          _noTextPages.contains(idx) ||
          _autoFailedPages.contains(idx)) {
        return;
      }
      _translatePage(idx, silent: true);
    });
  }

  Future<void> _translateBatch({
    required List<int> pageIndices,
    required String label,
  }) async {
    final queue = ComicTranslationQueue.instance;
    if (queue.isRunning) {
      _showSnack('Очередь перевода уже работает');
      return;
    }
    final targets = pageIndices
        .where((i) =>
            i >= 0 &&
            i < _pages.length &&
            !_pages[i].isTranslated &&
            !_translatingPages.contains(i))
        .toList();
    if (targets.isEmpty) {
      _showSnack('Все страницы уже переведены');
      return;
    }
    final added = await queue.enqueue(
      bookId: widget.book.id,
      pageIndices: targets,
      targetLanguage: widget.initialSettings.targetLanguage,
      ocrScriptLabel: _ocrScriptLabel,
      label: label,
    );
    if (added == 0) {
      _showSnack('Все страницы уже переведены или стоят в очереди');
      return;
    }
    if (!mounted) return;
    _showSnack(
      'Перевод добавлен в очередь ($added стр.). Можно закрыть читалку — перевод продолжится в фоне',
    );
    _queueWasActiveForBook = true;
    unawaited(queue.start());
  }

  Future<void> _resumeQueueForBook() async {
    final queue = ComicTranslationQueue.instance;
    if (queue.isRunning) return;
    _queueWasActiveForBook = true;
    await queue.resume();
  }

  Future<void> _retryQueueErrors() async {
    final queue = ComicTranslationQueue.instance;
    if (queue.isRunning) return;
    _queueWasActiveForBook = true;
    final count = await queue.retryErrors(widget.book.id);
    if (count == 0) {
      _queueWasActiveForBook = false;
      _showSnack('Ошибочных страниц нет');
    }
  }

  Future<void> _clearCurrentPageTranslation() async {
    if (_pages.isEmpty) return;
    final idx = _currentPageIndex;
    final page = _pages[idx];
    if (page.id == null) return;
    await BookDatabase.instance.updateComicPageRegions(
      pageId: page.id!,
      regionsJson: '',
    );
    if (!mounted) return;
    setState(() {
      _pages[idx] = page.copyWith(regionsJson: '');
      _noTextPages.remove(idx);
      _autoFailedPages.remove(idx);
    });
    await _refreshChapterStatus(page.chapterIndex);
    _showSnack('Перевод страницы удалён');
  }

  // ---------------------------------------------------------------------------
  // UI: ридер
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _bg,
      body: Stack(
        key: _canvasKey,
        children: [
          Positioned.fill(child: _buildCanvas()),
          if (_showControls) Positioned(top: 0, left: 0, right: 0, child: _buildTopBar()),
          if (_showControls)
            Positioned(left: 0, right: 0, bottom: 0, child: _buildBottomBar()),
          if (_batchRunning) _buildBatchOverlay(),
          if (_loadingPageTranslating) _buildTranslatingOverlay(),
        ],
      ),
    );
  }

  bool get _loadingPageTranslating {
    for (int i = 0; i < _spreads.length; i++) {
      final spread = _spreads[i];
      if (spread.any((p) => _translatingPages.contains(p.pageIndex))) {
        final gIdx = _galleryIndexForPage(_currentPageIndex);
        if (i == gIdx) return true;
      }
    }
    if (_verticalMode) return _translatingPages.contains(_currentPageIndex);
    return false;
  }

  String? get _currentTranslatingStatus => _pageStatus[_currentPageIndex];

  Widget _buildCanvas() {
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(color: _accent),
      );
    }
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, color: Colors.redAccent, size: 44),
              const SizedBox(height: 12),
              Text(
                'Не удалось открыть комикс:\n$_loadError',
                textAlign: TextAlign.center,
                style: const TextStyle(color: _text),
              ),
              const SizedBox(height: 16),
              OutlinedButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Назад'),
              ),
            ],
          ),
        ),
      );
    }
    if (_pages.isEmpty) {
      return const Center(
        child: Text(
          'В этом комиксе нет страниц',
          style: TextStyle(color: _muted),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        _lastViewportWidth = constraints.maxWidth;
        final landscape = constraints.maxWidth > constraints.maxHeight;
        if (!_verticalMode) {
          final spreadActive = _spreadEnabled && landscape;
          if (_spreadActive != spreadActive) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _syncGalleryLayout(spreadActive);
            });
          }
        }
        if (_verticalMode) return _buildVerticalReader(constraints);
        return _buildPagedReader(constraints);
      },
    );
  }

  Widget _buildPagedReader(BoxConstraints constraints) {
    final spreads = _spreads.isEmpty
        ? <List<ComicPage>>[
            [_pages[_currentPageIndex.clamp(0, _pages.length - 1)]]
          ]
        : _spreads;
    final viewportSize = Size(constraints.maxWidth, constraints.maxHeight);

    return PhotoViewGallery.builder(
      itemCount: spreads.length,
      pageController: _galleryController,
      backgroundDecoration: const BoxDecoration(color: _bg),
      reverse: _rtl,
      scrollPhysics: const PageScrollPhysics(),
      scaleStateChangedCallback: (state) {
        final zoomed = state != PhotoViewScaleState.initial;
        if (zoomed != _isZoomed) {
          setState(() => _isZoomed = zoomed);
        }
      },
      onPageChanged: (index) {
        if (index < 0 || index >= _spreads.length) return;
        _setCurrentPage(_spreads[index].first.pageIndex);
      },
      builder: (context, index) {
        final spreadPages = spreads[index];
        return PhotoViewGalleryPageOptions.customChild(
          child: SizedBox(
            width: viewportSize.width,
            height: viewportSize.height,
            child: _PageCurl(
              controller: _galleryController!,
              index: index,
              rtl: _rtl,
              enabled: !_isZoomed,
              width: viewportSize.width,
              child: _buildSpreadContent(spreadPages),
            ),
          ),
          childSize: viewportSize,
          minScale: PhotoViewComputedScale.contained,
          initialScale: PhotoViewComputedScale.contained,
          maxScale: PhotoViewComputedScale.covered * 4.0,
          onTapUp: (ctx, details, value) {
            if (_isZoomed) return;
            if (_tryOpenBubbleInSpread(
              spreadPages,
              details.localPosition,
              viewportSize,
            )) {
              return;
            }
            _handleTap(details.localPosition, constraints.maxWidth);
          },
        );
      },
    );
  }

  Widget _buildSpreadContent(List<ComicPage> pages) {
    final totalAspect = pages.fold<double>(
      0,
      (acc, p) => acc + _aspectOf(p),
    );
    final ordered = _rtl ? pages.reversed.toList() : pages;
    return Center(
      child: AspectRatio(
        aspectRatio: totalAspect <= 0 ? 0.68 : totalAspect,
        child: Container(
          decoration: BoxDecoration(
            color: Colors.black,
            borderRadius: BorderRadius.circular(3),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.6),
                blurRadius: 18,
                spreadRadius: 1,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final page in ordered)
                      Expanded(child: _buildPageCanvas(page)),
                  ],
                ),
                if (ordered.length == 2)
                  IgnorePointer(
                    child: Center(
                      child: Container(
                        width: 26,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              Colors.black.withOpacity(0.0),
                              Colors.black.withOpacity(0.38),
                              Colors.black.withOpacity(0.0),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildVerticalReader(BoxConstraints constraints) {
    final width = constraints.maxWidth;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapUp: (details) {
        if (_tryOpenBubbleInVertical(details.localPosition, width)) return;
        final dx = details.localPosition.dx;
        if (dx < width * 0.22) {
          if (_rtl) {
            _goNext();
          } else {
            _goPrev();
          }
        } else if (dx > width * 0.78) {
          if (_rtl) {
            _goPrev();
          } else {
            _goNext();
          }
        } else {
          _toggleControls();
        }
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          if (notification is ScrollUpdateNotification ||
              notification is ScrollEndNotification) {
            final pixels = notification.metrics.pixels;
            final probe = pixels + constraints.maxHeight * 0.35;
            double acc = 0;
            int pageIdx = 0;
            for (int i = 0; i < _pages.length; i++) {
              acc += _verticalHeightForPage(i, width);
              if (probe < acc) {
                pageIdx = i;
                break;
              }
              pageIdx = i;
            }
            if (pageIdx != _currentPageIndex) {
              _setCurrentPage(pageIdx);
            }
          }
          return false;
        },
        child: ListView.builder(
          controller: _verticalController,
          padding: EdgeInsets.zero,
          itemCount: _pages.length,
          itemBuilder: (context, index) {
            final page = _pages[index];
            return SizedBox(
              width: width,
              height: _verticalHeightForPage(index, width),
              child: _buildPageCanvas(page),
            );
          },
        ),
      ),
    );
  }

  Widget _buildPageCanvas(ComicPage page) {
    return _ComicPageCanvas(
      page: page,
      showTranslation: _translationVisible,
    );
  }

  /// Ищет переведённое облачко под точкой (координаты нормализованы 0..1).
  ComicTextRegion? _hitRegion(ComicPage page, double nx, double ny) {
    // Небольшой запас, чтобы по маленьким облачкам было проще попасть.
    const pad = 0.012;
    for (final r in page.regions.reversed) {
      if (!r.hasTranslation) continue;
      final l = r.left.clamp(0.0, 1.0).toDouble();
      final t = r.top.clamp(0.0, 1.0).toDouble();
      final rr = r.right.clamp(0.0, 1.0).toDouble();
      final b = r.bottom.clamp(0.0, 1.0).toDouble();
      if (nx >= l - pad &&
          nx <= rr + pad &&
          ny >= t - pad &&
          ny <= b + pad) {
        return r;
      }
    }
    return null;
  }

  Rect _canvasGlobalRect(Rect local) {
    final box = _canvasKey.currentContext?.findRenderObject();
    if (box is RenderBox && box.hasSize) {
      return local.shift(box.localToGlobal(Offset.zero));
    }
    return local;
  }

  /// Тап по облачку в постраничном режиме: координаты приходят из
  /// PhotoView.onTapUp (относительно области просмотра).
  bool _tryOpenBubbleInSpread(
    List<ComicPage> pages,
    Offset localPosition,
    Size viewport,
  ) {
    if (!_translationVisible || pages.isEmpty) return false;
    final totalAspect = pages.fold<double>(
      0,
      (acc, p) => acc + _aspectOf(p),
    );
    final aspect = totalAspect <= 0 ? 0.68 : totalAspect;
    final spreadW = math.min(viewport.width, viewport.height * aspect);
    final spreadH = spreadW / aspect;
    final spreadRect = Rect.fromLTWH(
      (viewport.width - spreadW) / 2,
      (viewport.height - spreadH) / 2,
      spreadW,
      spreadH,
    );
    if (!spreadRect.contains(localPosition)) return false;
    final ordered = _rtl ? pages.reversed.toList() : pages;
    var slotLeft = spreadRect.left;
    for (final page in ordered) {
      final pageW = spreadW * _aspectOf(page) / aspect;
      if (localPosition.dx <= slotLeft + pageW) {
        final nx = ((localPosition.dx - slotLeft) / pageW).clamp(0.0, 1.0);
        final ny = ((localPosition.dy - spreadRect.top) / spreadH)
            .clamp(0.0, 1.0);
        final region = _hitRegion(page, nx, ny);
        if (region == null) return false;
        final localRect = Rect.fromLTWH(
          slotLeft + region.left.clamp(0.0, 1.0) * pageW,
          spreadRect.top + region.top.clamp(0.0, 1.0) * spreadH,
          region.width * pageW,
          region.height * spreadH,
        );
        _openEnlargedRegion(region, _canvasGlobalRect(localRect));
        return true;
      }
      slotLeft += pageW;
    }
    return false;
  }

  /// Тап по облачку в вертикальном (вебтун) режиме.
  bool _tryOpenBubbleInVertical(Offset localPosition, double width) {
    if (!_translationVisible || _pages.isEmpty) return false;
    final scroll =
        _verticalController.hasClients ? _verticalController.offset : 0.0;
    final contentY = scroll + localPosition.dy;
    var acc = 0.0;
    for (int i = 0; i < _pages.length; i++) {
      final h = _verticalHeightForPage(i, width);
      if (contentY >= acc && contentY < acc + h) {
        final page = _pages[i];
        final nx = (localPosition.dx / width).clamp(0.0, 1.0);
        final ny = ((contentY - acc) / h).clamp(0.0, 1.0);
        final region = _hitRegion(page, nx, ny);
        if (region == null) return false;
        final localRect = Rect.fromLTWH(
          region.left.clamp(0.0, 1.0) * width,
          acc - scroll + region.top.clamp(0.0, 1.0) * h,
          region.width * width,
          region.height * h,
        );
        _openEnlargedRegion(region, _canvasGlobalRect(localRect));
        return true;
      }
      acc += h;
    }
    return false;
  }

  /// Тап по переведённому «облачку» — оно «вылетает» из своего места
  /// и увеличивается до читаемой карточки по центру экрана.
  void _openEnlargedRegion(ComicTextRegion region, Rect originRect) {
    if (!region.hasTranslation) return;
    _removeBubbleOverlay();
    final overlay = Overlay.of(context, rootOverlay: true);
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _EnlargedBubbleOverlay(
        region: region,
        originRect: originRect,
        onClosed: () {
          if (_bubbleEntry == entry) _bubbleEntry = null;
          entry.remove();
        },
      ),
    );
    _bubbleEntry = entry;
    overlay.insert(entry);
  }

  void _removeBubbleOverlay() {
    final entry = _bubbleEntry;
    if (entry == null) return;
    _bubbleEntry = null;
    if (entry.mounted) entry.remove();
  }

  // ---------------------------------------------------------------------------
  // UI: панели управления
  // ---------------------------------------------------------------------------

  Chapter? get _currentChapter {
    if (_pages.isEmpty) return null;
    final chIdx = _pages[_currentPageIndex.clamp(0, _pages.length - 1)].chapterIndex;
    for (final ch in _chapters) {
      if (ch.index == chIdx) return ch;
    }
    return null;
  }

  double get _overallProgress {
    if (_pages.isEmpty) return 0;
    return ((_currentPageIndex + 1) / _pages.length).clamp(0.0, 1.0);
  }

  Widget _buildTopBar() {
    final chapter = _currentChapter;
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.black.withOpacity(0.86),
            Colors.black.withOpacity(0.55),
            Colors.transparent,
          ],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 4, 4, 18),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, color: _text),
                onPressed: () => Navigator.of(context).pop(),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.book.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: _text,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (chapter != null)
                      Text(
                        chapter.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: _muted, fontSize: 11.5),
                      ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Перевод',
                icon: const Icon(Icons.g_translate, color: _text),
                onPressed: _openTranslateSheet,
              ),
              IconButton(
                tooltip: 'Содержание',
                icon: const Icon(Icons.grid_view_rounded, color: _text),
                onPressed: _openTocSheet,
              ),
              IconButton(
                tooltip: 'Настройки читалки',
                icon: const Icon(Icons.tune, color: _text),
                onPressed: _openSettingsSheet,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar() {
    final total = _pages.length;
    final displayPage = (_sliderValue ?? _currentPageIndex.toDouble())
            .round()
            .clamp(0, total - 1) +
        1;
    final isCurrentTranslated =
        _pages.isNotEmpty && _pages[_currentPageIndex.clamp(0, total - 1)].isTranslated;
    final isCurrentTranslating =
        _translatingPages.contains(_currentPageIndex);

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [
            Colors.black.withOpacity(0.92),
            Colors.black.withOpacity(0.6),
            Colors.transparent,
          ],
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 26, 16, 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Text(
                    '$displayPage / $total',
                    style: const TextStyle(
                      color: _text,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '${(_overallProgress * 100).round()}%',
                    style: const TextStyle(color: _muted, fontSize: 12),
                  ),
                ],
              ),
              SizedBox(
                height: 28,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    activeTrackColor: _accent,
                    inactiveTrackColor: Colors.white.withOpacity(0.2),
                    thumbColor: _accent,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 14,
                    ),
                  ),
                  child: Slider(
                    min: 0,
                    max: (total - 1).toDouble().clamp(1.0, 99999.0),
                    value: (_sliderValue ?? _currentPageIndex.toDouble())
                        .clamp(0.0, (total - 1).toDouble().clamp(1.0, 99999.0)),
                    onChanged: (v) => setState(() => _sliderValue = v),
                    onChangeEnd: (v) {
                      setState(() => _sliderValue = null);
                      _jumpToPage(v.round());
                    },
                  ),
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _bottomAction(
                    icon: isCurrentTranslating
                        ? Icons.hourglass_top
                        : (isCurrentTranslated
                            ? Icons.g_translate
                            : Icons.translate),
                    label: isCurrentTranslating
                        ? 'Переводим...'
                        : (isCurrentTranslated ? 'Переведено' : 'Перевести'),
                    active: isCurrentTranslated,
                    onTap: isCurrentTranslating
                        ? null
                        : () {
                            if (isCurrentTranslated) {
                              _openTranslateSheet();
                            } else {
                              _translatePage(_currentPageIndex);
                            }
                          },
                  ),
                  _bottomAction(
                    icon: _translationVisible
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    label: _translationVisible ? 'Перевод' : 'Оригинал',
                    active: _translationVisible,
                    onTap: () {
                      setState(() {
                        _translationVisible = !_translationVisible;
                      });
                      _savePrefBool(
                        'comic_show_translation',
                        _translationVisible,
                      );
                      if (_translationVisible) _maybeAutoTranslateCurrent();
                    },
                  ),
                  _bottomAction(
                    icon: Icons.swap_horiz,
                    label: _rtl ? 'RTL' : 'LTR',
                    active: _rtl,
                    onTap: () {
                      setState(() => _rtl = !_rtl);
                      _savePrefBool('comic_rtl', _rtl);
                      _syncGalleryToCurrent();
                    },
                  ),
                  _bottomAction(
                    icon: _verticalMode
                        ? Icons.view_agenda_outlined
                        : Icons.auto_stories_outlined,
                    label: _verticalMode ? 'Лента' : 'Страницы',
                    active: _verticalMode,
                    onTap: () => _setVerticalMode(!_verticalMode),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _bottomAction({
    required IconData icon,
    required String label,
    required bool active,
    VoidCallback? onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 21,
              color: onTap == null
                  ? _muted
                  : (active ? _accent : _text),
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                color: active ? _accent : _muted,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBatchOverlay() {
    final qs = _queueState;
    final progress =
        qs.sessionTotal <= 0 ? null : qs.sessionDone / qs.sessionTotal;
    final title = qs.label.isNotEmpty ? qs.label : 'Перевод комикса';
    final pageInfo = qs.activePageNumber > 0
        ? ' • стр. ${qs.activePageNumber} из ${qs.totalPages}'
        : '';
    final stage = qs.rateLimitWaitSeconds > 0
        ? qs.stage
        : (qs.waitingNetwork ? 'Ждём подключение к сети...' : qs.stage);
    final statusLine = qs.sessionTotal > 0
        ? 'Готово ${qs.sessionDone} из ${qs.sessionTotal}$pageInfo'
        : pageInfo;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Material(
        color: _surface.withOpacity(0.96),
        elevation: 8,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.translate,
                            size: 14,
                            color: _accent,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: _text,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        stage.isNotEmpty
                            ? '$statusLine • $stage'
                            : statusLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: _muted, fontSize: 11.5),
                      ),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: progress,
                          minHeight: 4,
                          backgroundColor: Colors.white.withOpacity(0.1),
                          color: _accent,
                        ),
                      ),
                    ],
                  ),
                ),
                TextButton(
                  onPressed: () {
                    _queue.pause();
                    _showSnack(
                      'Перевод остановится после текущей страницы. Его можно продолжить позже',
                    );
                  },
                  child: const Text(
                    'Стоп',
                    style: TextStyle(color: _accent),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTranslatingOverlay() {
    final status = _currentTranslatingStatus ?? 'Распознаём текст...';
    return Positioned.fill(
      child: IgnorePointer(
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.82),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: _accent.withOpacity(0.4)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: _accent,
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  status,
                  style: const TextStyle(
                    color: _text,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // UI: шторки
  // ---------------------------------------------------------------------------

  void _setVerticalMode(bool value) {
    if (_verticalMode == value) return;
    setState(() {
      _verticalMode = value;
    });
    _savePrefBool('comic_vertical', value);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_verticalMode) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _jumpVerticalToCurrent(animate: false);
        });
      } else {
        _syncGalleryToCurrent();
      }
    });
  }

  Future<void> _openTranslateSheet() async {
    if (_pages.isEmpty) return;
    final chapter = _currentChapter;
    final chapterIndices = chapter == null
        ? <int>[]
        : _chapterPageIndices(chapter.index);
    final chapterUntranslated =
        chapterIndices.where((i) => !_pages[i].isTranslated).length;
    final allUntranslated =
        _pages.where((p) => !p.isTranslated).length;
    final isOffline =
        widget.initialSettings.engineMode == TranslationEngineMode.offlineLocal ||
            widget.initialSettings.engineMode ==
                TranslationEngineMode.offlineNeural ||
            !widget.initialSettings.hasAnyOnlineKey;
    final engineBadge = widget.initialSettings.engineMode ==
            TranslationEngineMode.offlineNeural
        ? 'Оф.ИИ (OPUS-MT)'
        : isOffline
            ? 'Офлайн ML Kit'
            : 'ИИ-перевод';
    final pendingCount = await _queue.pendingCount(widget.book.id);
    final errorCount = await _queue.errorCount(widget.book.id);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: _surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final current = _pages.isNotEmpty
                ? _pages[_currentPageIndex.clamp(0, _pages.length - 1)]
                : null;
            final translated = current?.isTranslated ?? false;
            return SafeArea(
              top: false,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 38,
                        height: 4,
                        decoration: BoxDecoration(
                          color: _muted.withOpacity(0.4),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        const Icon(Icons.g_translate, color: _accent, size: 20),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text(
                            'Перевод страницы',
                            style: TextStyle(
                              color: _text,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: _accent.withOpacity(0.14),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            engineBadge,
                            style: const TextStyle(
                              color: _accent,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Текст распознаётся на странице (OCR) и переводится поверх исходных реплик. Тап по переводу показывает оригинал.',
                      style: const TextStyle(color: _muted, fontSize: 12),
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: _accent,
                      title: const Text(
                        'Показывать перевод',
                        style: TextStyle(color: _text, fontSize: 14),
                      ),
                      value: _translationVisible,
                      onChanged: (v) {
                        setState(() => _translationVisible = v);
                        _savePrefBool('comic_show_translation', v);
                        setModalState(() {});
                        if (v) _maybeAutoTranslateCurrent();
                      },
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: _accent,
                      title: const Text(
                        'Авто-перевод при открытии страницы',
                        style: TextStyle(color: _text, fontSize: 14),
                      ),
                      value: _autoTranslate,
                      onChanged: (v) {
                        setState(() => _autoTranslate = v);
                        _savePrefBool('comic_auto_translate', v);
                        setModalState(() {});
                        if (v) _maybeAutoTranslateCurrent();
                      },
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Язык распознавания (OCR)',
                      style: TextStyle(
                        color: _muted,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: ComicPageTranslator.scriptLabels.keys.map((label) {
                        final selected = label == _ocrScriptLabel;
                        return InkWell(
                          borderRadius: BorderRadius.circular(18),
                          onTap: () {
                            setState(() => _ocrScriptLabel = label);
                            _savePrefString('comic_ocr_script', label);
                            setModalState(() {});
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: selected
                                  ? _accent.withOpacity(0.2)
                                  : Colors.white.withOpacity(0.05),
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(
                                color: selected
                                    ? _accent
                                    : Colors.white.withOpacity(0.12),
                              ),
                            ),
                            child: Text(
                              label,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: selected ? _accent : _text,
                                fontWeight: selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                    const Divider(color: Colors.white12, height: 22),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.translate, color: _accent),
                      title: const Text(
                        'Перевести эту страницу',
                        style: TextStyle(color: _text, fontSize: 14),
                      ),
                      subtitle: Text(
                        'Стр. ${_currentPageIndex + 1} / ${_pages.length}',
                        style: const TextStyle(color: _muted, fontSize: 11.5),
                      ),
                      onTap: () {
                        Navigator.of(ctx).pop();
                        if (_queue.isTranslatingPage(
                          widget.book.id,
                          _currentPageIndex,
                        )) {
                          _showSnack('Страница уже переводится');
                          return;
                        }
                        _translatePage(_currentPageIndex);
                      },
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      enabled: chapterUntranslated > 0 && !_queue.isRunning,
                      leading: const Icon(Icons.menu_book, color: _accent),
                      title: Text(
                        'Перевести главу${chapter != null ? ' «${chapter.title}»' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: _text, fontSize: 14),
                      ),
                      subtitle: Text(
                        'Осталось страниц: $chapterUntranslated',
                        style: const TextStyle(color: _muted, fontSize: 11.5),
                      ),
                      onTap: chapter == null
                          ? null
                          : () {
                              Navigator.of(ctx).pop();
                              _translateBatch(
                                pageIndices: chapterIndices,
                                label: 'Перевод главы',
                              );
                            },
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      enabled: allUntranslated > 0 && !_queue.isRunning,
                      leading: const Icon(Icons.auto_stories, color: _accent),
                      title: const Text(
                        'Перевести весь том',
                        style: TextStyle(color: _text, fontSize: 14),
                      ),
                      subtitle: Text(
                        'Осталось страниц: $allUntranslated',
                        style: const TextStyle(color: _muted, fontSize: 11.5),
                      ),
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _translateBatch(
                          pageIndices:
                              List<int>.generate(_pages.length, (i) => i),
                          label: 'Перевод тома',
                        );
                      },
                    ),
                    if (_queue.isRunning)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(
                          Icons.pause_circle_outline,
                          color: _accent,
                        ),
                        title: const Text(
                          'Остановить очередь перевода',
                          style: TextStyle(color: _text, fontSize: 14),
                        ),
                        subtitle: const Text(
                          'Текущая страница будет доделана',
                          style: TextStyle(color: _muted, fontSize: 11.5),
                        ),
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _queue.pause();
                          _showSnack(
                            'Перевод остановится после текущей страницы. Его можно продолжить позже',
                          );
                        },
                      )
                    else if (pendingCount > 0)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(
                          Icons.play_circle_outline,
                          color: _accent,
                        ),
                        title: const Text(
                          'Продолжить очередь перевода',
                          style: TextStyle(color: _text, fontSize: 14),
                        ),
                        subtitle: Text(
                          'В очереди страниц: $pendingCount'
                          '${errorCount > 0 ? ', с ошибками: $errorCount' : ''}',
                          style: const TextStyle(
                            color: _muted,
                            fontSize: 11.5,
                          ),
                        ),
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _resumeQueueForBook();
                        },
                      ),
                    if (!_queue.isRunning && errorCount > 0)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.refresh, color: _accent),
                        title: const Text(
                          'Повторить ошибочные страницы',
                          style: TextStyle(color: _text, fontSize: 14),
                        ),
                        subtitle: Text(
                          'Страниц с ошибками: $errorCount',
                          style: const TextStyle(
                            color: _muted,
                            fontSize: 11.5,
                          ),
                        ),
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _retryQueueErrors();
                        },
                      ),
                    if (!_queue.isRunning && (pendingCount > 0 || errorCount > 0))
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(
                          Icons.clear_all,
                          color: Colors.redAccent,
                        ),
                        title: const Text(
                          'Очистить очередь перевода',
                          style: TextStyle(
                            color: Colors.redAccent,
                            fontSize: 14,
                          ),
                        ),
                        subtitle: const Text(
                          'Убрать ожидающие и ошибочные страницы из очереди',
                          style: TextStyle(color: _muted, fontSize: 11.5),
                        ),
                        onTap: () async {
                          Navigator.of(ctx).pop();
                          final removed =
                              await _queue.cancelBook(widget.book.id);
                          _showSnack('Удалено из очереди: $removed');
                        },
                      ),
                    if (translated)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(
                          Icons.delete_outline,
                          color: Colors.redAccent,
                        ),
                        title: const Text(
                          'Убрать перевод со страницы',
                          style: TextStyle(
                            color: Colors.redAccent,
                            fontSize: 14,
                          ),
                        ),
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _clearCurrentPageTranslation();
                        },
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _openSettingsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: _surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            return SafeArea(
              top: false,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 38,
                        height: 4,
                        decoration: BoxDecoration(
                          color: _muted.withOpacity(0.4),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Чтение комикса',
                      style: TextStyle(
                        color: _text,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 10),
                    const Text(
                      'Режим просмотра',
                      style: TextStyle(
                        color: _muted,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: _settingChip(
                            label: 'Страницы',
                            icon: Icons.auto_stories_outlined,
                            selected: !_verticalMode,
                            onTap: () {
                              _setVerticalMode(false);
                              setModalState(() {});
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _settingChip(
                            label: 'Лента (вебтун)',
                            icon: Icons.view_agenda_outlined,
                            selected: _verticalMode,
                            onTap: () {
                              _setVerticalMode(true);
                              setModalState(() {});
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: _accent,
                      title: const Text(
                        'Разворот из двух страниц (в альбомной ориентации)',
                        style: TextStyle(color: _text, fontSize: 14),
                      ),
                      value: _spreadEnabled,
                      onChanged: (v) {
                        setState(() => _spreadEnabled = v);
                        _savePrefBool('comic_spread', v);
                        setModalState(() {});
                      },
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: _accent,
                      title: const Text(
                        'Манга: читать справа налево (RTL)',
                        style: TextStyle(color: _text, fontSize: 14),
                      ),
                      value: _rtl,
                      onChanged: (v) {
                        setState(() => _rtl = v);
                        _savePrefBool('comic_rtl', v);
                        setModalState(() {});
                        _syncGalleryToCurrent();
                      },
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Тап по бокам — листать, по центру — скрыть/показать панели. Щипок двумя пальцами — зум, двойной тап — увеличение. Тап по переводу — показать оригинал.',
                      style: TextStyle(color: _muted, fontSize: 12, height: 1.35),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _settingChip({
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
        decoration: BoxDecoration(
          color: selected
              ? _accent.withOpacity(0.18)
              : Colors.white.withOpacity(0.04),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? _accent : Colors.white.withOpacity(0.12),
            width: selected ? 1.6 : 1,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 17, color: selected ? _accent : _text),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: selected ? _accent : _text,
                fontSize: 12.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openTocSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: _surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final height = MediaQuery.of(ctx).size.height * 0.65;
        return SizedBox(
          height: height,
          child: Column(
            children: [
              const SizedBox(height: 10),
              Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: _muted.withOpacity(0.4),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 6),
                child: Row(
                  children: [
                    const Text(
                      'Содержание',
                      style: TextStyle(
                        color: _text,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      'Страниц: ${_pages.length}',
                      style: const TextStyle(color: _muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView.builder(
                  itemCount: _chapters.length,
                  itemBuilder: (context, i) {
                    final ch = _chapters[i];
                    final indices = _chapterPageIndices(ch.index);
                    if (indices.isEmpty) return const SizedBox.shrink();
                    final first = indices.first;
                    final last = indices.last;
                    final translated =
                        indices.where((idx) => _pages[idx].isTranslated).length;
                    final isCurrent = _pages.isNotEmpty &&
                        _pages[_currentPageIndex.clamp(0, _pages.length - 1)]
                                .chapterIndex ==
                            ch.index;
                    return ListTile(
                      dense: true,
                      leading: CircleAvatar(
                        radius: 13,
                        backgroundColor: isCurrent
                            ? _accent
                            : Colors.white.withOpacity(0.08),
                        child: Text(
                          '${i + 1}',
                          style: TextStyle(
                            fontSize: 11,
                            color: isCurrent ? Colors.black : _muted,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      title: Text(
                        ch.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isCurrent ? _accent : _text,
                          fontSize: 13.5,
                          fontWeight:
                              isCurrent ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                      subtitle: Text(
                        'Стр. ${first + 1}–${last + 1} • переведено $translated/${indices.length}',
                        style:
                            const TextStyle(color: _muted, fontSize: 11.5),
                      ),
                      trailing: translated == indices.length
                          ? const Icon(
                              Icons.check_circle,
                              color: _accent,
                              size: 18,
                            )
                          : null,
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _jumpToPage(first);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ComicPageCanvas extends StatelessWidget {
  final ComicPage page;
  final bool showTranslation;

  const _ComicPageCanvas({
    required this.page,
    required this.showTranslation,
  });

  @override
  Widget build(BuildContext context) {
    final regions = page.regions;
    final aspect =
        (page.width > 0 && page.height > 0) ? page.width / page.height : 0.68;

    return AspectRatio(
      aspectRatio: aspect.clamp(0.15, 4.0).toDouble(),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth;
          final h = constraints.maxHeight;
          return Stack(
            fit: StackFit.expand,
            children: [
              Image.file(
                File(page.imagePath),
                fit: BoxFit.fill,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
                errorBuilder: (_, __, ___) => Container(
                  color: const Color(0xFF1B1714),
                  alignment: Alignment.center,
                  child: const Icon(
                    Icons.broken_image_outlined,
                    color: Colors.white38,
                    size: 48,
                  ),
                ),
              ),
              if (showTranslation)
                for (final region in regions)
                  _buildRegionOverlay(region, w, h),
            ],
          );
        },
      ),
    );
  }

  Widget _buildRegionOverlay(
    ComicTextRegion region,
    double w,
    double h,
  ) {
    if (!region.hasTranslation) return const SizedBox.shrink();
    final left = region.left.clamp(0.0, 1.0) * w;
    final top = region.top.clamp(0.0, 1.0) * h;
    final width = region.width * w;
    final height = region.height * h;
    if (width < 4 || height < 4) return const SizedBox.shrink();

    final text = region.translatedText;
    final radius = (width * 0.06).clamp(2.0, 8.0).toDouble();

    return Positioned(
      left: left,
      top: top,
      width: width,
      height: height,
      child: IgnorePointer(
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: width * 0.045,
            vertical: height * 0.04,
          ),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Color(region.bgColor),
            borderRadius: BorderRadius.circular(radius),
          ),
          child: LayoutBuilder(
            builder: (ctx, rc) {
              return FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.center,
                child: SizedBox(
                  width: rc.maxWidth,
                  child: Text(
                    text,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Color(region.textColor),
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      height: 1.12,
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Реалистичное 3D-перелистывание страницы комикса: лист поворачивается
/// вокруг корешка с перспективой, изгибается (блик + тень у сгиба),
/// отбрасывает тень на следующую страницу и показывает оборотную сторону.
class _PageCurl extends StatelessWidget {
  final PageController controller;
  final int index;
  final bool rtl;
  final bool enabled;
  final double width;
  final Widget child;

  const _PageCurl({
    required this.controller,
    required this.index,
    required this.rtl,
    required this.enabled,
    required this.width,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return AnimatedBuilder(
      animation: controller,
      child: child,
      builder: (context, child) {
        if (!controller.hasClients) return child!;
        final page = controller.page;
        if (page == null) return child!;
        final delta = (index - page).clamp(-1.0, 1.0);
        // Гасим собственный сдвиг PageView — страницы стоят на своих местах,
        // а перелистывание делает сам лист.
        final pinDx = rtl ? delta * width : -delta * width;
        final base = page.floor();
        final frac = (page - base).clamp(0.0, 1.0);
        final turning = frac > 0.0005 && frac < 0.9995;

        if (index < base || index > base + 1) {
          return Transform.translate(
            offset: Offset(pinDx, 0),
            child: child,
          );
        }

        if (index == base) {
          if (!turning) {
            return delta.abs() < 0.0005
                ? child!
                : Transform.translate(
                    offset: Offset(pinDx, 0),
                    child: child,
                  );
          }
          // Страница под перелистываемым листом: чуть проседает и темнеет
          // у корешка от падающей тени.
          final lift = math.sin(frac * math.pi);
          final shade = 0.46 * lift;
          final hinge = rtl ? Alignment.centerRight : Alignment.centerLeft;
          final far = rtl ? Alignment.centerLeft : Alignment.centerRight;
          return Transform.translate(
            offset: Offset(pinDx, 0),
            child: Transform.scale(
              scale: 1 - 0.02 * lift,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  child!,
                  if (shade > 0.001)
                    IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: hinge,
                            end: far,
                            stops: const [0.0, 0.38, 1.0],
                            colors: [
                              Colors.black.withOpacity(shade),
                              Colors.black.withOpacity(shade * 0.35),
                              Colors.transparent,
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        }

        // index == base + 1: сам перелистываемый лист.
        // folded: 1 — лист «сложен» за корешком, 0 — лежит ровно.
        final folded = 1 - frac;
        final angle = math.pi * folded * (rtl ? 1 : -1);
        final crease = math.sin(frac * math.pi);
        final frontVisible = folded < 0.5;
        final matrix = Matrix4.identity()
          ..setEntry(3, 2, 0.0011)
          ..rotateY(angle);
        final hinge = rtl ? Alignment.centerRight : Alignment.centerLeft;
        final far = rtl ? Alignment.centerLeft : Alignment.centerRight;
        return Transform.translate(
          offset: Offset(pinDx, 0),
          child: Transform(
            alignment: hinge,
            transform: matrix,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (frontVisible)
                  child!
                else
                  // Оборотная сторона листа.
                  Container(
                    color: const Color(0xFF15120F),
                    child: Opacity(
                      opacity: 0.12,
                      child: Transform(
                        alignment: Alignment.center,
                        transform: Matrix4.identity()
                          ..scale(-1.0, 1.0, 1.0),
                        child: child,
                      ),
                    ),
                  ),
                if (crease > 0.001)
                  IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: hinge,
                          end: far,
                          stops: const [0.0, 0.10, 0.55, 0.86, 1.0],
                          colors: [
                            Colors.black.withOpacity(0.45 * crease),
                            Colors.white.withOpacity(0.10 * crease),
                            Colors.transparent,
                            Colors.white.withOpacity(0.20 * crease),
                            Colors.black.withOpacity(0.24 * crease),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Увеличенное «облачко»: вылетает из места нажатого пузыря и плавно
/// занимает центр экрана. Тап мимо карточки — закрыть.
class _EnlargedBubbleOverlay extends StatefulWidget {
  final ComicTextRegion region;
  final Rect originRect;
  final VoidCallback onClosed;

  const _EnlargedBubbleOverlay({
    required this.region,
    required this.originRect,
    required this.onClosed,
  });

  @override
  State<_EnlargedBubbleOverlay> createState() =>
      _EnlargedBubbleOverlayState();
}

class _EnlargedBubbleOverlayState extends State<_EnlargedBubbleOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _showOriginal = false;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
    )..forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    _controller.reverse().whenComplete(() {
      if (mounted) widget.onClosed();
    });
  }

  @override
  Widget build(BuildContext context) {
    final region = widget.region;
    final bg = Color(region.bgColor);
    final fg = Color(region.textColor);
    final text = _showOriginal ? region.sourceText : region.translatedText;
    final len = text.length;
    final fontSize = len > 420 ? 18.0 : (len > 220 ? 20.0 : 23.0);
    final canToggle = region.sourceText.trim().isNotEmpty &&
        region.sourceText.trim() != region.translatedText.trim();
    final size = MediaQuery.of(context).size;
    final cardMaxW = math.min(size.width * 0.9, 520.0);

    return Material(
      type: MaterialType.transparency,
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _close,
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, _) => ColoredBox(
                  color: Colors.black.withOpacity(
                    0.72 * Curves.easeOut.transform(_controller.value),
                  ),
                ),
              ),
            ),
          ),
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, child) {
                final t = Curves.easeOutCubic.transform(_controller.value);
                final origin = widget.originRect;
                final grow = (origin.width / cardMaxW).clamp(0.12, 0.9);
                final scale = grow + (1 - grow) * t;
                final dx = (origin.center.dx - size.width / 2) * (1 - t);
                final dy = (origin.center.dy - size.height / 2) * (1 - t);
                return Opacity(
                  opacity: (0.35 + 0.65 * t).clamp(0.0, 1.0),
                  child: Transform.translate(
                    offset: Offset(dx, dy),
                    child: Transform.scale(scale: scale, child: child),
                  ),
                );
              },
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 40,
                  ),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: cardMaxW,
                        maxHeight: size.height * 0.72,
                      ),
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(22, 22, 22, 16),
                        decoration: BoxDecoration(
                          color: bg,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: fg.withOpacity(0.12),
                            width: 1.5,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(0.55),
                              blurRadius: 32,
                              offset: const Offset(0, 14),
                            ),
                          ],
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: SingleChildScrollView(
                                child: Text(
                                  text,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: fg,
                                    fontSize: fontSize,
                                    fontWeight: FontWeight.w600,
                                    height: 1.28,
                                  ),
                                ),
                              ),
                            ),
                            if (canToggle) ...[
                              const SizedBox(height: 14),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _BubbleToggleChip(
                                    label: 'Перевод',
                                    selected: !_showOriginal,
                                    color: fg,
                                    onTap: () => setState(
                                      () => _showOriginal = false,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  _BubbleToggleChip(
                                    label: 'Оригинал',
                                    selected: _showOriginal,
                                    color: fg,
                                    onTap: () => setState(
                                      () => _showOriginal = true,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BubbleToggleChip extends StatelessWidget {
  final String label;
  final bool selected;
  final Color color;
  final VoidCallback onTap;

  const _BubbleToggleChip({
    required this.label,
    required this.selected,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? color.withOpacity(0.16) : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: color.withOpacity(selected ? 0.55 : 0.2)),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: color.withOpacity(selected ? 1.0 : 0.65),
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}
