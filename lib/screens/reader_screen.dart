import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import '../db/book_database.dart';
import '../main.dart';
import '../models/book_models.dart';
import '../models/reader_theme_settings.dart';
import '../services/offline_translator_service.dart';
import '../services/settings_service.dart';
import '../services/translation_queue.dart';
import '../services/translator_service.dart';
import '../widgets/book_page_view.dart';

class _ScrollStreamEntry {
  final int chapterIndex;
  final String chapterTitle;
  final int minutesEstimate;
  final ParagraphItem? paragraph;
  final bool isChapterHeader;

  const _ScrollStreamEntry.header({
    required this.chapterIndex,
    required this.chapterTitle,
    required this.minutesEstimate,
  })  : paragraph = null,
        isChapterHeader = true;

  const _ScrollStreamEntry.paragraph({
    required this.chapterIndex,
    required this.chapterTitle,
    required this.minutesEstimate,
    required this.paragraph,
  }) : isChapterHeader = false;
}

class ReaderScreen extends StatefulWidget {
  final Book book;
  final TranslationQueueController queueController;
  final TranslatorService translatorService;
  final SettingsService settingsService;
  final TranslatorSettings initialSettings;
  final ValueChanged<TranslatorSettings> onSettingsChanged;

  const ReaderScreen({
    super.key,
    required this.book,
    required this.queueController,
    required this.translatorService,
    required this.settingsService,
    required this.initialSettings,
    required this.onSettingsChanged,
  });

  @override
  State<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends State<ReaderScreen> {
  static const int _lastPageSentinel = -1;
  static const MethodChannel _volumeKeyChannel =
      MethodChannel('transreader/volume_keys');

  List<Chapter> _chapters = [];
  List<ParagraphItem> _paragraphs = [];
  List<BookBookmark> _bookmarks = [];

  // Бесшовный поток глав для режима прокрутки
  final Map<int, List<ParagraphItem>> _loadedScrollChapters = {};
  List<_ScrollStreamEntry> _scrollEntries = [];
  bool _loadingAdjacentChapter = false;

  int _currentChapterIndex = 0;
  int _currentPageInChapter = 0;
  double _currentScrollOffset = 0.0;
  bool _loadingChapter = true;
  bool _showControls = true;
  String _scrollSelectedText = '';

  bool _mlKitModelReady = true;
  bool _downloadingDictInReader = false;

  // Яркость окна синхронизируется с системной (диапазон 0.0 .. 1.0)
  double _currentBrightness = 0.75;
  bool _showBrightnessHud = false;
  Timer? _brightnessHudTimer;

  // Автоскролл / автолистание
  bool _autoScrollEnabled = false;
  double _autoScrollSpeed = 1.0; // множитель скорости: 0.5x .. 3.0x
  Timer? _autoScrollTimer;
  int _autoPageTickCounter = 0;

  late TranslatorSettings _settings;
  late final ScrollController _scrollController;
  late final TextEditingController _chaptersAheadController;
  final FocusNode _keyboardFocusNode = FocusNode();

  final Map<String, String> _wordLookupCache = {};

  int? _scrollHighlightChapter;
  int? _scrollHighlightOrder;
  int? _scrollHighlightSourceToken;
  int? _scrollHighlightTranslatedToken;

  ReaderAppearance _appearance = const ReaderAppearance();

  TranslateMode _selectedMode = TranslateMode.nextChapters;
  int _chaptersAhead = 3;
  int _specificChapterIndex = 0;

  StreamSubscription<TranslationProgress>? _progressSub;
  Timer? _saveProgressDebounce;

  static const Set<String> _ignoredHelperWords = {
    'the',
    'a',
    'an',
    'to',
    'of',
    'is',
    'are',
    'was',
    'were',
    'be',
    'been',
    'being',
  };

  static const Map<String, List<String>> _pronounHints = {
    'его': ['his', 'him', 'its', 'it'],
    'её': ['her', 'hers', 'its', 'it'],
    'ее': ['her', 'hers', 'its', 'it'],
    'их': ['their', 'theirs', 'them', 'they'],
    'он': ['he', 'it'],
    'она': ['she', 'it'],
    'оно': ['it'],
    'они': ['they', 'them'],
    'я': ['i', 'me'],
    'мне': ['me', 'i'],
    'меня': ['me', 'my'],
    'мой': ['my', 'mine'],
    'моя': ['my', 'mine'],
    'мы': ['we', 'us'],
    'нас': ['us', 'we'],
    'наш': ['our', 'ours'],
    'ты': ['you'],
    'вы': ['you'],
    'вас': ['you'],
    'ваш': ['your', 'yours'],
    'твой': ['your', 'yours'],
    'это': ['it', 'this', 'that'],
    'этот': ['this', 'that'],
    'тот': ['that', 'those'],
    'his': ['его', 'свой', 'свою', 'своего'],
    'him': ['его', 'ему', 'ним'],
    'her': ['её', 'ее', 'ей', 'свою'],
    'their': ['их', 'свои', 'своих'],
    'them': ['их', 'им', 'ними'],
    'it': ['это', 'его', 'её', 'ее', 'он', 'она', 'оно'],
    'its': ['его', 'её', 'ее', 'свой'],
    'he': ['он'],
    'she': ['она'],
    'they': ['они'],
  };

  @override
  void initState() {
    super.initState();
    _settings = widget.initialSettings;
    _currentChapterIndex = widget.book.lastChapterIndex;
    _currentPageInChapter = widget.book.lastPageIndex;
    _currentScrollOffset = widget.book.lastScrollOffset;
    _specificChapterIndex = widget.book.lastChapterIndex;
    _currentBrightness =
        GlobalScreenOverlayController.instance.screenBrightness.value;

    _chaptersAheadController = TextEditingController(text: '$_chaptersAhead');
    _scrollController = ScrollController(
      initialScrollOffset: _currentScrollOffset,
    )..addListener(_onScrollChanged);

    _volumeKeyChannel.setMethodCallHandler((call) async {
      if (!mounted || !_appearance.volumeButtonsTurnPages) return;
      if (call.method == 'onVolumeKey') {
        if (call.arguments == 'down') {
          _turnPageForward();
        } else if (call.arguments == 'up') {
          _turnPageBackward();
        }
      }
    });

    _initData();
    _progressSub = widget.queueController.progressStream.listen((p) {
      if (p.activeBookId == widget.book.id) {
        _refreshCurrentChapter(silent: true);
        _refreshChaptersList();
      }
    });
  }

  Future<void> _syncVolumeKeyInterception() async {
    final shouldIntercept = mounted && _appearance.volumeButtonsTurnPages;
    try {
      await _volumeKeyChannel.invokeMethod<void>(
        'setIntercept',
        {'enabled': shouldIntercept},
      );
    } catch (_) {}
  }

  int _estimateMinutesForParagraphs(List<ParagraphItem> items) {
    int words = 0;
    for (final p in items) {
      final t = _appearance.isOriginalOnly
          ? p.sourceText
          : (p.translatedText ?? p.sourceText);
      words += t.split(RegExp(r'\s+')).length;
    }
    return (words / 190).ceil().clamp(1, 999);
  }

  void _rebuildScrollEntries() {
    final sortedIndices = _loadedScrollChapters.keys.toList()..sort();
    final built = <_ScrollStreamEntry>[];
    for (final chIdx in sortedIndices) {
      final items = _loadedScrollChapters[chIdx] ?? const [];
      final title = (chIdx >= 0 && chIdx < _chapters.length)
          ? _chapters[chIdx].title
          : 'Глава ${chIdx + 1}';
      final mins = _estimateMinutesForParagraphs(items);
      built.add(
        _ScrollStreamEntry.header(
          chapterIndex: chIdx,
          chapterTitle: title,
          minutesEstimate: mins,
        ),
      );
      for (final p in items) {
        built.add(
          _ScrollStreamEntry.paragraph(
            chapterIndex: chIdx,
            chapterTitle: title,
            minutesEstimate: mins,
            paragraph: p,
          ),
        );
      }
    }
    _scrollEntries = built;
  }

  Future<void> _appendNextChapterToScrollStream() async {
    if (_loadingAdjacentChapter) return;
    final maxLoaded = _loadedScrollChapters.keys.isEmpty
        ? _currentChapterIndex
        : (_loadedScrollChapters.keys.toList()..sort()).last;
    final nextIdx = maxLoaded + 1;
    if (nextIdx >= _chapters.length) return;

    _loadingAdjacentChapter = true;
    try {
      final nextItems = await BookDatabase.instance.getChapterParagraphs(
        widget.book.id,
        nextIdx,
      );
      if (!mounted) return;
      _loadedScrollChapters[nextIdx] = nextItems;
      _rebuildScrollEntries();
      setState(() {});
    } finally {
      if (mounted) {
        _loadingAdjacentChapter = false;
      }
    }
  }

  Future<void> _prependPreviousChapterToScrollStream() async {
    if (_loadingAdjacentChapter || !_scrollController.hasClients) return;
    final minLoaded = _loadedScrollChapters.keys.isEmpty
        ? _currentChapterIndex
        : (_loadedScrollChapters.keys.toList()..sort()).first;
    final prevIdx = minLoaded - 1;
    if (prevIdx < 0) return;

    _loadingAdjacentChapter = true;
    try {
      final prevItems = await BookDatabase.instance.getChapterParagraphs(
        widget.book.id,
        prevIdx,
      );
      if (!mounted || !_scrollController.hasClients) return;

      final oldMax = _scrollController.position.maxScrollExtent;
      final oldOffset = _scrollController.offset;

      _loadedScrollChapters[prevIdx] = prevItems;
      _rebuildScrollEntries();
      setState(() {});

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        final newMax = _scrollController.position.maxScrollExtent;
        final addedHeight = (newMax - oldMax).clamp(0.0, 999999.0);
        final target = (oldOffset + addedHeight)
            .clamp(0.0, _scrollController.position.maxScrollExtent);
        _scrollController.jumpTo(target);
      });
    } finally {
      if (mounted) {
        _loadingAdjacentChapter = false;
      }
    }
  }

  void _onScrollChanged() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    _currentScrollOffset = _scrollController.offset;
    _scheduleSaveReadingProgress();

    if (_appearance.pageMode == ReaderPageMode.scroll && !_loadingChapter) {
      if (pos.maxScrollExtent > 0 &&
          pos.pixels >= pos.maxScrollExtent - 260.0) {
        _appendNextChapterToScrollStream();
      } else if (pos.pixels <= 140.0) {
        _prependPreviousChapterToScrollStream();
      }
    }
  }

  void _toggleFullscreenControls() {
    if (_appearance.pageMode == ReaderPageMode.scroll &&
        _scrollController.hasClients &&
        _scrollController.position.maxScrollExtent > 0) {
      final ratio = (_scrollController.offset /
              _scrollController.position.maxScrollExtent)
          .clamp(0.0, 1.0);
      setState(() => _showControls = !_showControls);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients) {
          final target = ratio * _scrollController.position.maxScrollExtent;
          _scrollController.jumpTo(
            target.clamp(0.0, _scrollController.position.maxScrollExtent),
          );
        }
      });
    } else {
      setState(() => _showControls = !_showControls);
    }
  }

  void _scheduleSaveReadingProgress() {
    _saveProgressDebounce?.cancel();
    _saveProgressDebounce = Timer(const Duration(milliseconds: 450), () {
      _persistReadingProgressNow();
    });
  }

  Future<void> _persistReadingProgressNow() async {
    final safePage =
        _currentPageInChapter < 0 ? 0 : _currentPageInChapter;
    await BookDatabase.instance.updateBookReadingProgress(
      bookId: widget.book.id,
      chapterIndex: _currentChapterIndex,
      pageIndex: safePage,
      scrollOffset: _currentScrollOffset,
    );
  }

  void _setAutoScroll(bool enabled) {
    _autoScrollTimer?.cancel();
    _autoPageTickCounter = 0;

    if (!enabled) {
      if (mounted) {
        setState(() => _autoScrollEnabled = false);
      } else {
        _autoScrollEnabled = false;
      }
      return;
    }

    setState(() => _autoScrollEnabled = true);
    _autoScrollTimer = Timer.periodic(const Duration(milliseconds: 40), (timer) {
      if (!mounted || !_autoScrollEnabled) {
        timer.cancel();
        return;
      }
      if (_loadingChapter) return;

      if (_appearance.pageMode == ReaderPageMode.scroll) {
        if (!_scrollController.hasClients) return;
        final pos = _scrollController.position;
        if (pos.maxScrollExtent <= 0) return;

        final stepPx = (1.15 * _autoScrollSpeed).clamp(0.4, 5.5);
        final nextOffset = _scrollController.offset + stepPx;
        if (nextOffset >= pos.maxScrollExtent - 1.0) {
          _scrollController.jumpTo(pos.maxScrollExtent);
          if (!_loadingAdjacentChapter) {
            _appendNextChapterToScrollStream();
          }
        } else {
          _scrollController.jumpTo(nextOffset);
        }
      } else {
        _autoPageTickCounter++;
        final ticksPerPage =
            (135 / _autoScrollSpeed.clamp(0.5, 3.0)).round().clamp(35, 300);
        if (_autoPageTickCounter >= ticksPerPage) {
          _autoPageTickCounter = 0;
          setState(() => _currentPageInChapter++);
        }
      }
    });
  }

  Future<void> _initData() async {
    final sysBrightness =
        await GlobalScreenOverlayController.instance.syncFromSystemBrightness();
    final savedAppearance = await ReaderAppearance.load();
    final dictReady = await OfflineTranslatorService.instance.isPairDownloaded(
      targetLanguage: _settings.targetLanguage,
    );
    await _refreshBookmarks();
    GlobalScreenOverlayController.instance.blueLightFilter.value =
        savedAppearance.blueLightFilter;
    if (mounted) {
      setState(() {
        _currentBrightness = sysBrightness;
        _appearance = savedAppearance;
        _mlKitModelReady = dictReady;
      });
    }
    await _syncVolumeKeyInterception();
    await _refreshChaptersList();

    final freshBook = await BookDatabase.instance.getBookById(widget.book.id);
    final startChapter =
        freshBook?.lastChapterIndex ?? widget.book.lastChapterIndex;
    final startPage = freshBook?.lastPageIndex ?? widget.book.lastPageIndex;
    final startScroll =
        freshBook?.lastScrollOffset ?? widget.book.lastScrollOffset;

    await _loadChapter(
      startChapter,
      startPage: startPage,
      startScrollOffset: startScroll,
      saveProgress: false,
    );
  }

  Future<void> _refreshBookmarks() async {
    final list = await BookDatabase.instance.getBookmarksForBook(widget.book.id);
    if (mounted) {
      setState(() => _bookmarks = list);
    }
  }

  Future<void> _addQuickBookmark() async {
    final chapterTitle = _chapters.isNotEmpty
        ? _chapters[_currentChapterIndex].title
        : 'Глава ${_currentChapterIndex + 1}';

    final preview = _paragraphs.isNotEmpty
        ? (_paragraphs.first.translatedText ?? _paragraphs.first.sourceText)
        : chapterTitle;

    await BookDatabase.instance.addBookmark(
      BookBookmark(
        bookId: widget.book.id,
        chapterIndex: _currentChapterIndex,
        chapterTitle: chapterTitle,
        pageIndex: _currentPageInChapter < 0 ? 0 : _currentPageInChapter,
        quoteText: preview.length > 110
            ? '${preview.substring(0, 110)}...'
            : preview,
        noteText:
            'Закладка (стр. ${(_currentPageInChapter < 0 ? 0 : _currentPageInChapter) + 1})',
        colorHex: 0xFFD98A3C,
        createdAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await _refreshBookmarks();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        duration: Duration(seconds: 2),
        content: Text('Закладка сохранена!'),
      ),
    );
  }

  Future<void> _saveHighlightedQuote(
    String quoteText,
    int colorHex,
    int pageIdx,
  ) async {
    final clean = quoteText.trim();
    if (clean.isEmpty) return;

    final chapterTitle = _chapters.isNotEmpty
        ? _chapters[_currentChapterIndex].title
        : 'Глава ${_currentChapterIndex + 1}';

    await BookDatabase.instance.addBookmark(
      BookBookmark(
        bookId: widget.book.id,
        chapterIndex: _currentChapterIndex,
        chapterTitle: chapterTitle,
        pageIndex: pageIdx,
        quoteText: clean,
        noteText: 'Цитата',
        colorHex: colorHex,
        createdAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await _refreshBookmarks();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        duration: Duration(seconds: 2),
        content: Text('Цитата выделена и сохранена в закладки!'),
      ),
    );
  }

  void _handleBrightnessDelta(double delta) {
    final nextBrightness = (_currentBrightness + delta * 1.15).clamp(0.0, 1.0);
    GlobalScreenOverlayController.instance.setBrightness(nextBrightness);
    setState(() {
      _currentBrightness = nextBrightness;
      _showBrightnessHud = true;
    });
    _brightnessHudTimer?.cancel();
    _brightnessHudTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _showBrightnessHud = false);
    });
  }

  void _turnPageForward() {
    if (_appearance.pageMode == ReaderPageMode.scroll) {
      if (_scrollController.hasClients) {
        final pos = _scrollController.position;
        _scrollController.animateTo(
          (pos.pixels + 440).clamp(0.0, pos.maxScrollExtent),
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    } else {
      setState(() => _currentPageInChapter++);
    }
  }

  void _turnPageBackward() {
    if (_appearance.pageMode == ReaderPageMode.scroll) {
      if (_scrollController.hasClients) {
        final pos = _scrollController.position;
        _scrollController.animateTo(
          (pos.pixels - 440).clamp(0.0, pos.maxScrollExtent),
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    } else {
      if (_currentPageInChapter > 0) {
        setState(() => _currentPageInChapter--);
      } else if (_currentChapterIndex > 0) {
        _loadChapter(
          _currentChapterIndex - 1,
          startPage: _lastPageSentinel,
        );
      }
    }
  }

  KeyEventResult _onHardwareKeyEvent(FocusNode node, KeyEvent event) {
    if (!_appearance.volumeButtonsTurnPages) {
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.audioVolumeDown) {
      _turnPageForward();
      return KeyEventResult.handled;
    } else if (event.logicalKey == LogicalKeyboardKey.audioVolumeUp) {
      _turnPageBackward();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _downloadBilingualDictionary() async {
    setState(() => _downloadingDictInReader = true);
    try {
      await OfflineTranslatorService.instance.downloadLanguagePair(
        targetLanguage: _settings.targetLanguage,
      );
      if (!mounted) return;
      _wordLookupCache.clear();
      setState(() => _mlKitModelReady = true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Словарь загружен! Подсветка слов теперь работает за 0 мс.',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
        ),
      );
    } finally {
      if (mounted) setState(() => _downloadingDictInReader = false);
    }
  }

  void _updateAppearance(ReaderAppearance next) {
    final volumeChanged =
        next.volumeButtonsTurnPages != _appearance.volumeButtonsTurnPages;
    final displayChanged = next.textDisplay != _appearance.textDisplay;
    GlobalScreenOverlayController.instance.blueLightFilter.value =
        next.blueLightFilter;
    setState(() => _appearance = next);
    if (displayChanged && _loadedScrollChapters.isNotEmpty) {
      _rebuildScrollEntries();
    }
    next.save();
    if (volumeChanged) {
      _syncVolumeKeyInterception();
    }
  }

  Future<void> _toggleQuickEngine(bool useOffline) async {
    final nextMode = useOffline
        ? TranslationEngineMode.offlineLocal
        : TranslationEngineMode.groqCloud;
    final updated = _settings.copyWith(engineMode: nextMode);
    await widget.settingsService.saveSettings(updated);
    widget.translatorService.settings = updated;
    widget.queueController.updateSettings(updated);
    widget.onSettingsChanged(updated);
    if (mounted) {
      setState(() => _settings = updated);
    }
  }

  Future<void> _refreshChaptersList() async {
    final chs = await BookDatabase.instance.getChapters(widget.book.id);
    if (!mounted) return;
    setState(() {
      _chapters = chs;
      if (_specificChapterIndex >= _chapters.length) {
        _specificChapterIndex = (_chapters.length - 1).clamp(0, _chapters.length);
      }
    });
    if (_loadedScrollChapters.isNotEmpty) {
      _rebuildScrollEntries();
    }
  }

  Future<void> _loadChapter(
    int index, {
    int startPage = 0,
    double startScrollOffset = 0.0,
    bool saveProgress = true,
  }) async {
    if (_chapters.isEmpty) return;
    final safeIdx = index.clamp(0, _chapters.length - 1);
    setState(() {
      _currentChapterIndex = safeIdx;
      _currentPageInChapter = startPage;
      _currentScrollOffset = startScrollOffset;
      _loadingChapter = true;
      _scrollHighlightChapter = null;
      _scrollHighlightOrder = null;
      _scrollHighlightSourceToken = null;
      _scrollHighlightTranslatedToken = null;
    });
    final items = await BookDatabase.instance.getChapterParagraphs(
      widget.book.id,
      safeIdx,
    );
    if (!mounted) return;

    _loadedScrollChapters
      ..clear()
      ..[safeIdx] = items;
    _rebuildScrollEntries();

    setState(() {
      _paragraphs = items;
      _loadingChapter = false;
    });

    if (_appearance.pageMode == ReaderPageMode.scroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients) {
          final maxScroll = _scrollController.position.maxScrollExtent;
          final targetOffset = startScrollOffset >= 900000.0
              ? maxScroll
              : startScrollOffset.clamp(0.0, maxScroll);
          _scrollController.jumpTo(targetOffset);
          _currentScrollOffset = targetOffset;
        }
      });
    }

    if (saveProgress) {
      await _persistReadingProgressNow();
    }
  }

  Future<void> _refreshCurrentChapter({bool silent = false}) async {
    if (_chapters.isEmpty) return;
    if (!silent) setState(() => _loadingChapter = true);
    final items = await BookDatabase.instance.getChapterParagraphs(
      widget.book.id,
      _currentChapterIndex,
    );
    if (!mounted) return;
    _loadedScrollChapters[_currentChapterIndex] = items;
    _rebuildScrollEntries();
    setState(() {
      _paragraphs = items;
      _loadingChapter = false;
    });
  }

  void _startQueue({
    TranslateMode? overrideMode,
    int? overrideAhead,
    bool forceRetranslate = false,
  }) {
    final parsedAhead = int.tryParse(_chaptersAheadController.text.trim());
    final effectiveAhead =
        (overrideAhead ?? parsedAhead ?? _chaptersAhead).clamp(1, 500);

    setState(() {
      _chaptersAhead = effectiveAhead;
      _chaptersAheadController.text = '$effectiveAhead';
    });

    widget.queueController.startTranslation(
      bookId: widget.book.id,
      bookTitle: widget.book.title,
      currentReadingChapter: _currentChapterIndex,
      mode: overrideMode ?? _selectedMode,
      chaptersAhead: effectiveAhead,
      specificChapterIndex: _specificChapterIndex,
      forceRetranslate: forceRetranslate,
      targetLanguage: _settings.targetLanguage,
    );
  }

  Future<void> _confirmAndRetranslate() async {
    final scopeText = _selectedMode == TranslateMode.fullBook
        ? 'всей книги'
        : _selectedMode == TranslateMode.specificChapter
            ? 'главы №${_specificChapterIndex + 1}'
            : 'ближайших ${_chaptersAheadController.text} глав (начиная с текущей)';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Перевести повторно?'),
        content: Text(
          'Старый перевод для $scopeText будет удалён и выполнен заново выбранным движком.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Перевести заново'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      _startQueue(forceRetranslate: true);
    }
  }

  Future<String> _lookupWordInContext({
    required String tappedWord,
    required String sourceParagraph,
    required String targetParagraph,
    required double relativePosition,
  }) async {
    final cacheKey =
        '${tappedWord.toLowerCase()}_${sourceParagraph.hashCode}';
    if (_wordLookupCache.containsKey(cacheKey)) {
      return _wordLookupCache[cacheKey]!;
    }
    final res = await widget.translatorService.findCounterpartWordInContext(
      tappedWord: tappedWord,
      sourceParagraph: sourceParagraph,
      targetParagraph: targetParagraph,
      relativePosition: relativePosition,
    );
    if (res.isNotEmpty) {
      _wordLookupCache[cacheKey] = res;
    }
    return res;
  }

  Future<void> _saveToDictionaryDirectly(String selectedText) async {
    final clean = selectedText.trim();
    if (clean.isEmpty) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 1),
        content: Text('Переводим и сохраняем «$clean»...'),
      ),
    );

    try {
      final translated = await widget.translatorService.translateSelection(
        selectedText: clean,
        targetLanguage: _settings.targetLanguage,
      );

      await BookDatabase.instance.addDictionaryEntry(
        DictionaryEntry(
          sourceText: clean,
          translatedText: translated,
          bookTitle: widget.book.title,
          createdAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('В словаре: $clean — $translated'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось добавить в словарь: $e')),
      );
    }
  }

  void _showSelectionTranslationSheet(String selectedText) {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    bool saved = false;

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.translate, color: palette.accent, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Быстрый перевод фрагмента',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: palette.text,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: palette.background,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      selectedText,
                      style: TextStyle(
                        fontSize: 14,
                        fontStyle: FontStyle.italic,
                        color: palette.secondaryText,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  FutureBuilder<String>(
                    future: widget.translatorService.translateSelection(
                      selectedText: selectedText,
                      targetLanguage: _settings.targetLanguage,
                    ),
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting) {
                        return Row(
                          children: [
                            SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: palette.accent,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Text(
                              'Переводим...',
                              style: TextStyle(color: palette.text),
                            ),
                          ],
                        );
                      }
                      if (snapshot.hasError) {
                        return Text(
                          'Не удалось перевести: ${snapshot.error}',
                          style: const TextStyle(color: Colors.redAccent),
                        );
                      }
                      final resultText = snapshot.data ?? '';
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SelectableText(
                            resultText,
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w500,
                              height: 1.4,
                              color: palette.text,
                            ),
                          ),
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            onPressed: saved
                                ? null
                                : () async {
                                    await BookDatabase.instance
                                        .addDictionaryEntry(
                                      DictionaryEntry(
                                        sourceText: selectedText,
                                        translatedText: resultText,
                                        bookTitle: widget.book.title,
                                        createdAt: DateTime.now()
                                            .millisecondsSinceEpoch,
                                      ),
                                    );
                                    setModalState(() => saved = true);
                                  },
                            icon: Icon(
                              saved ? Icons.check : Icons.bookmark_add_outlined,
                              color: palette.accent,
                            ),
                            label: Text(
                              saved
                                  ? 'Сохранено в словарь'
                                  : 'Сохранить в словарь',
                              style: TextStyle(color: palette.text),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  void _openTocAndBookmarksSheet() {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    double sliderChapter = _currentChapterIndex.toDouble();

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return DefaultTabController(
          length: 2,
          child: StatefulBuilder(
            builder: (ctx, setModalState) {
              final maxCh = (_chapters.length - 1).clamp(0, 99999);
              final pct = _chapters.isEmpty
                  ? 0
                  : (((sliderChapter.round() + 1) / _chapters.length) * 100)
                      .round();

              return SizedBox(
                height: MediaQuery.of(ctx).size.height * 0.78,
                child: Column(
                  children: [
                    const SizedBox(height: 10),
                    Container(
                      width: 38,
                      height: 4,
                      decoration: BoxDecoration(
                        color: palette.secondaryText.withOpacity(0.4),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                'Навигация по книге ($pct%)',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: palette.text,
                                ),
                              ),
                              Text(
                                'Глава ${sliderChapter.round() + 1} из ${_chapters.length}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: palette.secondaryText,
                                ),
                              ),
                            ],
                          ),
                          if (maxCh > 0)
                            Slider(
                              min: 0,
                              max: maxCh.toDouble(),
                              divisions: maxCh,
                              activeColor: palette.accent,
                              value: sliderChapter.clamp(0, maxCh.toDouble()),
                              onChanged: (v) {
                                setModalState(() => sliderChapter = v);
                              },
                              onChangeEnd: (v) {
                                Navigator.of(ctx).pop();
                                _loadChapter(v.round());
                              },
                            ),
                        ],
                      ),
                    ),
                    TabBar(
                      labelColor: palette.accent,
                      unselectedLabelColor: palette.secondaryText,
                      indicatorColor: palette.accent,
                      tabs: [
                        Tab(text: 'Оглавление (${_chapters.length})'),
                        Tab(text: 'Закладки и цитаты (${_bookmarks.length})'),
                      ],
                    ),
                    Expanded(
                      child: TabBarView(
                        children: [
                          ListView.builder(
                            itemCount: _chapters.length,
                            itemBuilder: (context, index) {
                              final ch = _chapters[index];
                              final isCurrent = index == _currentChapterIndex;
                              return ListTile(
                                dense: true,
                                leading: CircleAvatar(
                                  radius: 13,
                                  backgroundColor: isCurrent
                                      ? palette.accent
                                      : palette.background,
                                  child: Text(
                                    '${index + 1}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: isCurrent
                                          ? Colors.white
                                          : palette.secondaryText,
                                    ),
                                  ),
                                ),
                                title: Text(
                                  ch.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: isCurrent
                                        ? FontWeight.bold
                                        : FontWeight.normal,
                                    color: isCurrent
                                        ? palette.accent
                                        : palette.text,
                                  ),
                                ),
                                trailing: Text(
                                  _statusLabel(ch.status),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: palette.secondaryText,
                                  ),
                                ),
                                onTap: () {
                                  Navigator.of(ctx).pop();
                                  _loadChapter(index);
                                },
                              );
                            },
                          ),
                          _bookmarks.isEmpty
                              ? Center(
                                  child: Text(
                                    'Пока нет закладок и выделенных цитат',
                                    style: TextStyle(
                                      color: palette.secondaryText,
                                    ),
                                  ),
                                )
                              : ListView.builder(
                                  itemCount: _bookmarks.length,
                                  itemBuilder: (context, index) {
                                    final b = _bookmarks[index];
                                    return ListTile(
                                      leading: Icon(
                                        Icons.bookmark,
                                        color: Color(b.colorHex),
                                      ),
                                      title: Text(
                                        b.quoteText,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13,
                                          color: palette.text,
                                        ),
                                      ),
                                      subtitle: Text(
                                        '${b.chapterTitle} • стр. ${b.pageIndex + 1}',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: palette.secondaryText,
                                        ),
                                      ),
                                      trailing: IconButton(
                                        icon: const Icon(
                                          Icons.delete_outline,
                                          size: 18,
                                          color: Colors.redAccent,
                                        ),
                                        onPressed: () async {
                                          if (b.id != null) {
                                            await BookDatabase.instance
                                                .deleteBookmark(b.id!);
                                            await _refreshBookmarks();
                                            setModalState(() {});
                                          }
                                        },
                                      ),
                                      onTap: () {
                                        Navigator.of(ctx).pop();
                                        _loadChapter(
                                          b.chapterIndex,
                                          startPage: b.pageIndex,
                                        );
                                      },
                                    );
                                  },
                                ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }

  void _openSearchSheet() {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    final searchCtrl = TextEditingController();
    List<SearchHit> hits = [];
    bool searching = false;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            Future<void> runSearch(String q) async {
              if (q.trim().length < 2) {
                setModalState(() => hits = []);
                return;
              }
              setModalState(() => searching = true);
              final found = await BookDatabase.instance.searchInBook(
                widget.book.id,
                q,
              );
              setModalState(() {
                hits = found;
                searching = false;
              });
            }

            return Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                16,
                16,
                MediaQuery.of(ctx).viewInsets.bottom + 16,
              ),
              child: SizedBox(
                height: MediaQuery.of(ctx).size.height * 0.65,
                child: Column(
                  children: [
                    TextField(
                      controller: searchCtrl,
                      autofocus: true,
                      style: TextStyle(color: palette.text),
                      onChanged: runSearch,
                      decoration: InputDecoration(
                        hintText: 'Поиск слова или имени по всей книге...',
                        hintStyle: TextStyle(color: palette.secondaryText),
                        prefixIcon: Icon(Icons.search, color: palette.accent),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (searching)
                      LinearProgressIndicator(color: palette.accent),
                    Expanded(
                      child: hits.isEmpty
                          ? Center(
                              child: Text(
                                searchCtrl.text.trim().length < 2
                                    ? 'Введите минимум 2 символа'
                                    : 'Ничего не найдено',
                                style: TextStyle(color: palette.secondaryText),
                              ),
                            )
                          : ListView.separated(
                              itemCount: hits.length,
                              separatorBuilder: (_, __) => Divider(
                                height: 1,
                                color: palette.secondaryText.withOpacity(0.15),
                              ),
                              itemBuilder: (context, index) {
                                final h = hits[index];
                                return ListTile(
                                  title: Text(
                                    'Гл. ${h.chapterIndex + 1}: ${h.chapterTitle}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.bold,
                                      color: palette.accent,
                                    ),
                                  ),
                                  subtitle: Text(
                                    h.snippet,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: palette.text,
                                    ),
                                  ),
                                  onTap: () {
                                    Navigator.of(ctx).pop();
                                    final estPage = (h.orderIndex ~/ 4);
                                    _loadChapter(
                                      h.chapterIndex,
                                      startPage: estPage,
                                    );
                                  },
                                );
                              },
                            ),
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

  String _statusLabel(ChapterStatus status) {
    switch (status) {
      case ChapterStatus.completed:
        return 'Готова';
      case ChapterStatus.inProgress:
        return 'Переводится';
      case ChapterStatus.partial:
        return 'Частично';
      case ChapterStatus.pending:
        return 'Не переведена';
    }
  }

  String _formatWaitTime(int totalSeconds) {
    if (totalSeconds < 60) {
      return '$totalSeconds сек';
    }
    final mins = totalSeconds ~/ 60;
    final secs = totalSeconds % 60;
    return secs > 0 ? '$mins мин $secs сек' : '$mins мин';
  }

  void _openAppearanceSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final palette = ReaderPalette.of(_appearance.colorTheme);
            final isOffline =
                _settings.engineMode == TranslationEngineMode.offlineLocal;

            void apply(ReaderAppearance next) {
              _updateAppearance(next);
              setModalState(() {});
            }

            return Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.85,
              ),
              decoration: BoxDecoration(
                color: palette.surface,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(20),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 38,
                        height: 4,
                        decoration: BoxDecoration(
                          color: palette.secondaryText.withOpacity(0.4),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Типографика, тема и переводчик',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                        color: palette.text,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'Движок перевода',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: palette.secondaryText,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        _modeChip(
                          palette: palette,
                          icon: Icons.bolt,
                          label: 'ИИ-модели',
                          selected: !isOffline,
                          onTap: () async {
                            await _toggleQuickEngine(false);
                            setModalState(() {});
                          },
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.offline_pin_outlined,
                          label: 'Офлайн-словарь',
                          selected: isOffline,
                          onTap: () async {
                            await _toggleQuickEngine(true);
                            setModalState(() {});
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'Отображение текста',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: palette.secondaryText,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        _modeChip(
                          palette: palette,
                          icon: Icons.translate,
                          label: 'Перевод',
                          selected: _appearance.textDisplay ==
                              ReaderTextDisplay.translationOnly,
                          onTap: () => apply(
                            _appearance.copyWith(
                              textDisplay: ReaderTextDisplay.translationOnly,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.vertical_split,
                          label: 'Билингва',
                          selected: _appearance.textDisplay ==
                              ReaderTextDisplay.bilingual,
                          onTap: () => apply(
                            _appearance.copyWith(
                              textDisplay: ReaderTextDisplay.bilingual,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.menu_book,
                          label: 'Оригинал',
                          selected: _appearance.textDisplay ==
                              ReaderTextDisplay.originalOnly,
                          onTap: () => apply(
                            _appearance.copyWith(
                              textDisplay: ReaderTextDisplay.originalOnly,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'Гарнитура шрифта',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: palette.secondaryText,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        _modeChip(
                          palette: palette,
                          icon: Icons.auto_stories_outlined,
                          label: 'Книжный Serif',
                          selected:
                              _appearance.fontFamily == ReaderFontFamily.serif,
                          onTap: () => apply(
                            _appearance.copyWith(
                              fontFamily: ReaderFontFamily.serif,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.font_download_outlined,
                          label: 'Системный',
                          selected:
                              _appearance.fontFamily == ReaderFontFamily.system,
                          onTap: () => apply(
                            _appearance.copyWith(
                              fontFamily: ReaderFontFamily.system,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.code,
                          label: 'Моно',
                          selected: _appearance.fontFamily ==
                              ReaderFontFamily.monospace,
                          onTap: () => apply(
                            _appearance.copyWith(
                              fontFamily: ReaderFontFamily.monospace,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'Цветовая схема',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: palette.secondaryText,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: ReaderColorTheme.values.map((t) {
                        final itemPalette = ReaderPalette.of(t);
                        final selected = _appearance.colorTheme == t;
                        return Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(12),
                              onTap: () =>
                                  apply(_appearance.copyWith(colorTheme: t)),
                              child: Container(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 10),
                                decoration: BoxDecoration(
                                  color: itemPalette.background,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: selected
                                        ? palette.accent
                                        : palette.secondaryText
                                            .withOpacity(0.3),
                                    width: selected ? 2.2 : 1,
                                  ),
                                ),
                                child: Column(
                                  children: [
                                    Text(
                                      'Аа',
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color: itemPalette.text,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      itemPalette.name,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: itemPalette.secondaryText,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'Режим листания',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: palette.secondaryText,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        _modeChip(
                          palette: palette,
                          icon: Icons.swap_vert,
                          label: 'Прокрутка',
                          selected:
                              _appearance.pageMode == ReaderPageMode.scroll,
                          onTap: () => apply(
                            _appearance.copyWith(
                              pageMode: ReaderPageMode.scroll,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.swipe,
                          label: 'Листание',
                          selected:
                              _appearance.pageMode == ReaderPageMode.pageSlide,
                          onTap: () => apply(
                            _appearance.copyWith(
                              pageMode: ReaderPageMode.pageSlide,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.auto_stories,
                          label: 'Книга 3D',
                          selected:
                              _appearance.pageMode == ReaderPageMode.pageCurl,
                          onTap: () => apply(
                            _appearance.copyWith(
                              pageMode: ReaderPageMode.pageCurl,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Размер шрифта: ${_appearance.fontSize.toInt()} pt',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: palette.secondaryText,
                          ),
                        ),
                        Text(
                          'Поля: ${_appearance.horizontalMargin.toInt()} px',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: palette.secondaryText,
                          ),
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: Slider(
                            min: 13,
                            max: 28,
                            divisions: 15,
                            activeColor: palette.accent,
                            value: _appearance.fontSize,
                            onChanged: (v) =>
                                apply(_appearance.copyWith(fontSize: v)),
                          ),
                        ),
                        Expanded(
                          child: Slider(
                            min: 10,
                            max: 44,
                            divisions: 17,
                            activeColor: palette.accent,
                            value: _appearance.horizontalMargin,
                            onChanged: (v) => apply(
                              _appearance.copyWith(horizontalMargin: v),
                            ),
                          ),
                        ),
                      ],
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Межстрочный интервал: ${_appearance.lineHeight.toStringAsFixed(2)}',
                          style: TextStyle(
                            fontSize: 12,
                            color: palette.secondaryText,
                          ),
                        ),
                        Text(
                          'Фильтр синего: ${(_appearance.blueLightFilter * 100).round()}%',
                          style: TextStyle(
                            fontSize: 12,
                            color: palette.secondaryText,
                          ),
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: Slider(
                            min: 1.2,
                            max: 2.0,
                            divisions: 8,
                            activeColor: palette.accent,
                            value: _appearance.lineHeight,
                            onChanged: (v) =>
                                apply(_appearance.copyWith(lineHeight: v)),
                          ),
                        ),
                        Expanded(
                          child: Slider(
                            min: 0.0,
                            max: 0.45,
                            divisions: 9,
                            activeColor: Colors.amber,
                            value: _appearance.blueLightFilter,
                            onChanged: (v) => apply(
                              _appearance.copyWith(blueLightFilter: v),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Автоскролл (${_autoScrollEnabled ? "ВКЛ" : "ВЫКЛ"})',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: palette.text,
                          ),
                        ),
                        Text(
                          'Скорость: ${_autoScrollSpeed.toStringAsFixed(1)}x',
                          style: TextStyle(
                            fontSize: 12,
                            color: palette.accent,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        Switch(
                          activeColor: palette.accent,
                          value: _autoScrollEnabled,
                          onChanged: (val) {
                            _setAutoScroll(val);
                            setModalState(() {});
                          },
                        ),
                        Expanded(
                          child: Slider(
                            min: 0.5,
                            max: 3.0,
                            divisions: 10,
                            activeColor: palette.accent,
                            value: _autoScrollSpeed,
                            onChanged: (v) {
                              setModalState(() => _autoScrollSpeed = v);
                              setState(() => _autoScrollSpeed = v);
                            },
                          ),
                        ),
                      ],
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: palette.accent,
                      title: Text(
                        'Выравнивание по ширине (книжный блок)',
                        style: TextStyle(fontSize: 13, color: palette.text),
                      ),
                      value: _appearance.justifyText,
                      onChanged: (v) =>
                          apply(_appearance.copyWith(justifyText: v)),
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: palette.accent,
                      title: Text(
                        'Красная строка (отступ абзацев)',
                        style: TextStyle(fontSize: 13, color: palette.text),
                      ),
                      value: _appearance.paragraphIndent,
                      onChanged: (v) =>
                          apply(_appearance.copyWith(paragraphIndent: v)),
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: palette.accent,
                      title: Text(
                        'Листать страницы кнопками громкости (отключаемо)',
                        style: TextStyle(fontSize: 13, color: palette.text),
                      ),
                      value: _appearance.volumeButtonsTurnPages,
                      onChanged: (v) => apply(
                        _appearance.copyWith(volumeButtonsTurnPages: v),
                      ),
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

  Widget _modeChip({
    required ReaderPalette palette,
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
          decoration: BoxDecoration(
            color: selected
                ? palette.accent.withOpacity(0.18)
                : palette.background,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected
                  ? palette.accent
                  : palette.secondaryText.withOpacity(0.25),
              width: selected ? 1.8 : 1,
            ),
          ),
          child: Column(
            children: [
              Icon(
                icon,
                size: 19,
                color: selected ? palette.accent : palette.text,
              ),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected ? palette.accent : palette.text,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<String> _tokenize(String text) {
    return RegExp(r"([\p{L}\p{N}'’-]+|[^\p{L}\p{N}'’-]+)", unicode: true)
        .allMatches(text)
        .map((m) => m.group(0)!)
        .toList();
  }

  String _normalizeWord(String raw) {
    return raw
        .toLowerCase()
        .replaceAll('ё', 'е')
        .replaceAll(RegExp(r"[^\p{L}\p{N}'’-]", unicode: true), '');
  }

  String _stemWord(String w) {
    if (w.length <= 3) return w;
    final stripped = w.replaceFirst(
      RegExp(
        r'(ами|ями|ому|ему|ого|его|ыми|ими|ться|тся|ешь|ете|ишь|ите|ать|ять|ить|еть|уть|ая|яя|ое|ее|ые|ие|ый|ий|ой|ах|ях|ом|ем|ам|ям|ов|ев|ей|ий|ую|юю|ing|ed|es|ly|er|est|s|а|я|о|е|у|ю|ы|и|ь)$',
      ),
      '',
    );
    return stripped.length >= 3 ? stripped : w;
  }

  String _transliterateRuToEn(String ru) {
    const map = {
      'а': 'a', 'б': 'b', 'в': 'v', 'г': 'g', 'д': 'd', 'е': 'e',
      'ж': 'zh', 'з': 'z', 'и': 'i', 'й': 'y', 'к': 'k', 'л': 'l',
      'м': 'm', 'н': 'n', 'о': 'o', 'п': 'p', 'р': 'r', 'с': 's',
      'т': 't', 'у': 'u', 'ф': 'f', 'х': 'h', 'ц': 'ts', 'ч': 'ch',
      'ш': 'sh', 'щ': 'sch', 'ы': 'y', 'э': 'e', 'ю': 'yu', 'я': 'ya',
    };
    final sb = StringBuffer();
    for (int i = 0; i < ru.length; i++) {
      final ch = ru[i];
      sb.write(map[ch] ?? ch);
    }
    return sb.toString();
  }

  int? _findBestMatchToken({
    required ParagraphItem paragraph,
    required String targetParagraph,
    required String tappedNormWord,
    required String candidateTranslation,
    required double relativePosition,
  }) {
    final tokens = _tokenize(targetParagraph);
    if (tokens.isEmpty) return null;

    final alignedFromAi = paragraph.wordAlignMap[tappedNormWord] ??
        paragraph.wordAlignMap[_stemWord(tappedNormWord)];

    final translatedWords = candidateTranslation
        .split(RegExp(r'\s+'))
        .map(_normalizeWord)
        .where((w) => w.isNotEmpty)
        .toList();

    final meaningfulTranslated = translatedWords
        .where((w) => !_ignoredHelperWords.contains(w))
        .toList();

    final effectiveTranslated = meaningfulTranslated.isNotEmpty
        ? meaningfulTranslated
        : translatedWords;

    final rawCandidates = <String>[
      if (alignedFromAi != null && alignedFromAi.isNotEmpty) alignedFromAi,
      ...effectiveTranslated,
      ...(_pronounHints[tappedNormWord] ?? const []),
      if (tappedNormWord.length >= 4) _transliterateRuToEn(tappedNormWord),
    ];

    final candidateStems = rawCandidates.map(_stemWord).toList();
    if (rawCandidates.isEmpty) return null;

    int? bestIdx;
    double bestScore = -1.0;

    for (int i = 0; i < tokens.length; i++) {
      final normW = _normalizeWord(tokens[i]);
      if (normW.isEmpty) continue;
      if (!_pronounHints.containsKey(tappedNormWord) &&
          _ignoredHelperWords.contains(normW)) {
        continue;
      }

      final stemW = _stemWord(normW);
      final posRatio = i / tokens.length;
      final posPenalty = (posRatio - relativePosition).abs() * 1.2;

      for (int cIdx = 0; cIdx < rawCandidates.length; cIdx++) {
        final cand = rawCandidates[cIdx];
        final candStem = candidateStems[cIdx];
        final candBonus = cIdx == 0 ? 0.5 : 0.0;

        if (normW == cand) {
          final score = 12.0 + candBonus - posPenalty;
          if (score > bestScore) {
            bestScore = score;
            bestIdx = i;
          }
        } else if (stemW.length >= 3 && stemW == candStem) {
          final score = 9.5 + candBonus - posPenalty;
          if (score > bestScore) {
            bestScore = score;
            bestIdx = i;
          }
        } else {
          final minLen = math.min(stemW.length, candStem.length);
          if (minLen >= 3) {
            int commonPrefix = 0;
            while (commonPrefix < minLen &&
                stemW[commonPrefix] == candStem[commonPrefix]) {
              commonPrefix++;
            }
            final ratio =
                commonPrefix / math.max(stemW.length, candStem.length);
            if (ratio >= 0.55) {
              final score = ratio * 6.5 + candBonus - posPenalty;
              if (score > bestScore) {
                bestScore = score;
                bestIdx = i;
              }
            }
          }
        }
      }
    }

    return bestIdx;
  }

  Future<void> _onScrollWordTap({
    required int chapterIndex,
    required ParagraphItem paragraph,
    required int tokenIndex,
    required String rawWord,
    required bool isOriginalText,
    required double relPos,
  }) async {
    final cleanWord = _normalizeWord(rawWord);
    if (cleanWord.isEmpty || !paragraph.isTranslated) return;

    if (_scrollHighlightChapter == chapterIndex &&
        _scrollHighlightOrder == paragraph.orderIndex &&
        ((isOriginalText && _scrollHighlightSourceToken == tokenIndex) ||
            (!isOriginalText &&
                _scrollHighlightTranslatedToken == tokenIndex))) {
      setState(() {
        _scrollHighlightChapter = null;
        _scrollHighlightOrder = null;
        _scrollHighlightSourceToken = null;
        _scrollHighlightTranslatedToken = null;
      });
      return;
    }

    final sourceText =
        isOriginalText ? paragraph.sourceText : paragraph.translatedText!;
    final targetText =
        isOriginalText ? paragraph.translatedText! : paragraph.sourceText;

    final instantMatch = _findBestMatchToken(
      paragraph: paragraph,
      targetParagraph: targetText,
      tappedNormWord: cleanWord,
      candidateTranslation: '',
      relativePosition: relPos,
    );

    setState(() {
      _scrollHighlightChapter = chapterIndex;
      _scrollHighlightOrder = paragraph.orderIndex;
      if (isOriginalText) {
        _scrollHighlightSourceToken = tokenIndex;
        _scrollHighlightTranslatedToken = instantMatch;
      } else {
        _scrollHighlightTranslatedToken = tokenIndex;
        _scrollHighlightSourceToken = instantMatch;
      }
    });

    if (instantMatch == null) {
      try {
        final candidate = await _lookupWordInContext(
          tappedWord: cleanWord,
          sourceParagraph: sourceText,
          targetParagraph: targetText,
          relativePosition: relPos,
        );
        if (!mounted) return;
        if (_scrollHighlightChapter != chapterIndex ||
            _scrollHighlightOrder != paragraph.orderIndex) {
          return;
        }

        final matchedToken = _findBestMatchToken(
          paragraph: paragraph,
          targetParagraph: targetText,
          tappedNormWord: cleanWord,
          candidateTranslation: candidate,
          relativePosition: relPos,
        );
        if (matchedToken != null) {
          setState(() {
            if (isOriginalText) {
              _scrollHighlightTranslatedToken = matchedToken;
            } else {
              _scrollHighlightSourceToken = matchedToken;
            }
          });
        }
      } catch (_) {}
    }
  }

  Widget _buildScrollInteractiveText({
    required ReaderPalette palette,
    required int chapterIndex,
    required ParagraphItem paragraph,
    required String text,
    required TextStyle baseStyle,
    required bool isOriginalText,
  }) {
    final formatted = _appearance.paragraphIndent
        ? '\u00A0\u00A0\u00A0\u00A0${text.trim()}'
        : text.trim();
    final activeToken = (_scrollHighlightChapter == chapterIndex &&
            _scrollHighlightOrder == paragraph.orderIndex)
        ? (isOriginalText
            ? _scrollHighlightSourceToken
            : _scrollHighlightTranslatedToken)
        : null;

    final markerColor = palette.brightness == Brightness.dark
        ? const Color(0xFFD98A3C).withOpacity(0.38)
        : const Color(0xFFFFD54F).withOpacity(0.78);

    final tokens = _tokenize(formatted);
    final spans = <InlineSpan>[];

    for (int i = 0; i < tokens.length; i++) {
      final token = tokens[i];
      final norm = _normalizeWord(token);
      final isWord = norm.isNotEmpty;
      final isHighlighted = isWord && activeToken != null && i == activeToken;

      if (!isWord) {
        spans.add(TextSpan(text: token));
      } else {
        final relPos = tokens.isEmpty ? 0.5 : i / tokens.length;
        spans.add(
          TextSpan(
            text: token,
            style: isHighlighted
                ? baseStyle.copyWith(
                    backgroundColor: markerColor,
                    fontWeight: FontWeight.w600,
                  )
                : null,
            recognizer: TapGestureRecognizer()
              ..onTap = () => _onScrollWordTap(
                    chapterIndex: chapterIndex,
                    paragraph: paragraph,
                    tokenIndex: i,
                    rawWord: token,
                    isOriginalText: isOriginalText,
                    relPos: relPos,
                  ),
          ),
        );
      }
    }

    return Text.rich(
      TextSpan(style: baseStyle, children: spans),
      textAlign: _appearance.textAlign,
    );
  }

  @override
  void dispose() {
    _autoScrollTimer?.cancel();
    try {
      _volumeKeyChannel.invokeMethod<void>('setIntercept', {'enabled': false});
    } catch (_) {}
    _brightnessHudTimer?.cancel();
    _saveProgressDebounce?.cancel();
    _persistReadingProgressNow();
    _progressSub?.cancel();
    _scrollController.dispose();
    _chaptersAheadController.dispose();
    _keyboardFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    final currentChapterTitle = _chapters.isNotEmpty
        ? _chapters[_currentChapterIndex].title
        : 'Глава 1';
    final isOfflineEngine =
        _settings.engineMode == TranslationEngineMode.offlineLocal;
    final chapterBookmarks = _bookmarks
        .where((b) => b.chapterIndex == _currentChapterIndex)
        .toList();

    return Focus(
      focusNode: _keyboardFocusNode,
      autofocus: true,
      onKeyEvent: _onHardwareKeyEvent,
      child: Theme(
        data: ThemeData(
          brightness: palette.brightness,
          scaffoldBackgroundColor: palette.background,
          colorScheme: ColorScheme.fromSeed(
            seedColor: palette.accent,
            brightness: palette.brightness,
          ),
          useMaterial3: true,
        ),
        child: Scaffold(
          backgroundColor: palette.background,
          appBar: AppBar(
            backgroundColor: palette.surface,
            foregroundColor: palette.text,
            elevation: 0,
            title: Text(
              widget.book.title,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: palette.text, fontSize: 16),
            ),
            actions: [
              IconButton(
                icon: Icon(
                  _autoScrollEnabled
                      ? Icons.pause_circle
                      : Icons.slow_motion_video,
                  color: _autoScrollEnabled ? palette.accent : palette.text,
                  size: 21,
                ),
                tooltip: _autoScrollEnabled
                    ? 'Остановить автоскролл'
                    : 'Включить автоскролл',
                onPressed: () => _setAutoScroll(!_autoScrollEnabled),
              ),
              IconButton(
                icon: Icon(Icons.search, color: palette.text, size: 21),
                tooltip: 'Поиск по книге',
                onPressed: _openSearchSheet,
              ),
              IconButton(
                icon: Icon(
                  Icons.bookmark_add_outlined,
                  color: palette.text,
                  size: 21,
                ),
                tooltip: 'Добавить закладку',
                onPressed: _addQuickBookmark,
              ),
              Padding(
                padding: const EdgeInsets.only(right: 2),
                child: ActionChip(
                  visualDensity: VisualDensity.compact,
                  avatar: Icon(
                    isOfflineEngine ? Icons.offline_pin : Icons.bolt,
                    size: 14,
                    color: palette.accent,
                  ),
                  label: Text(
                    isOfflineEngine ? 'Офл' : 'ИИ',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: palette.text,
                    ),
                  ),
                  backgroundColor: palette.background,
                  side: BorderSide(color: palette.accent.withOpacity(0.45)),
                  onPressed: () => _toggleQuickEngine(!isOfflineEngine),
                ),
              ),
              IconButton(
                icon: Icon(
                  _showControls ? Icons.fullscreen : Icons.fullscreen_exit,
                  color: palette.text,
                  size: 21,
                ),
                tooltip: _showControls ? 'Скрыть панель' : 'Показать панель',
                onPressed: _toggleFullscreenControls,
              ),
              IconButton(
                icon: Icon(Icons.text_fields, color: palette.text, size: 21),
                tooltip: 'Шрифт, тема и типографика',
                onPressed: _openAppearanceSheet,
              ),
            ],
          ),
          body: Stack(
            children: [
              Column(
                children: [
                  if (_showControls) ...[
                    StreamBuilder<TranslationProgress>(
                      stream: widget.queueController.progressStream,
                      initialData: widget.queueController.currentProgress,
                      builder: (context, snapshot) {
                        final p = snapshot.data ?? const TranslationProgress();
                        final isThisBook = p.activeBookId.isEmpty ||
                            p.activeBookId == widget.book.id;
                        final modelBadge = p.activeModel.isNotEmpty
                            ? ' • ${p.activeModel}'
                            : '';

                        return Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          color: palette.surface,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: DropdownButton<TranslateMode>(
                                      isExpanded: true,
                                      dropdownColor: palette.surface,
                                      style: TextStyle(
                                        color: palette.text,
                                        fontSize: 13,
                                      ),
                                      value: _selectedMode,
                                      items: const [
                                        DropdownMenuItem(
                                          value: TranslateMode.nextChapters,
                                          child: Text('+N глав вперёд'),
                                        ),
                                        DropdownMenuItem(
                                          value: TranslateMode.specificChapter,
                                          child: Text('Конкретная глава'),
                                        ),
                                        DropdownMenuItem(
                                          value: TranslateMode.fullBook,
                                          child: Text('Вся книга'),
                                        ),
                                      ],
                                      onChanged: p.isRunning
                                          ? null
                                          : (val) {
                                              if (val != null) {
                                                setState(() {
                                                  _selectedMode = val;
                                                  if (val ==
                                                      TranslateMode
                                                          .specificChapter) {
                                                    _specificChapterIndex =
                                                        _currentChapterIndex;
                                                  }
                                                });
                                              }
                                            },
                                    ),
                                  ),
                                  if (_selectedMode ==
                                      TranslateMode.nextChapters) ...[
                                    const SizedBox(width: 6),
                                    SizedBox(
                                      width: 54,
                                      height: 38,
                                      child: TextField(
                                        controller: _chaptersAheadController,
                                        enabled: !p.isRunning,
                                        keyboardType: TextInputType.number,
                                        textAlign: TextAlign.center,
                                        inputFormatters: [
                                          FilteringTextInputFormatter
                                              .digitsOnly,
                                        ],
                                        style: TextStyle(
                                          color: palette.text,
                                          fontSize: 14,
                                          fontWeight: FontWeight.bold,
                                        ),
                                        decoration: InputDecoration(
                                          contentPadding:
                                              const EdgeInsets.symmetric(
                                            horizontal: 4,
                                            vertical: 4,
                                          ),
                                          hintText: '3',
                                          border: OutlineInputBorder(
                                            borderRadius:
                                                BorderRadius.circular(8),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ] else if (_selectedMode ==
                                          TranslateMode.specificChapter &&
                                      _chapters.isNotEmpty) ...[
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: DropdownButton<int>(
                                        isExpanded: true,
                                        dropdownColor: palette.surface,
                                        style: TextStyle(
                                          color: palette.text,
                                          fontSize: 13,
                                        ),
                                        value: _specificChapterIndex.clamp(
                                          0,
                                          _chapters.length - 1,
                                        ),
                                        items: _chapters
                                            .map(
                                              (ch) => DropdownMenuItem(
                                                value: ch.index,
                                                child: Text(
                                                  'Гл. ${ch.index + 1}: ${ch.title}',
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                              ),
                                            )
                                            .toList(),
                                        onChanged: p.isRunning
                                            ? null
                                            : (val) {
                                                if (val != null) {
                                                  setState(
                                                    () =>
                                                        _specificChapterIndex =
                                                            val,
                                                  );
                                                }
                                              },
                                      ),
                                    ),
                                  ],
                                  const SizedBox(width: 6),
                                  if (p.isRunning)
                                    FilledButton.tonalIcon(
                                      onPressed: widget.queueController.stop,
                                      icon: const Icon(Icons.stop, size: 18),
                                      label: const Text('Стоп'),
                                    )
                                  else ...[
                                    FilledButton.icon(
                                      onPressed: () => _startQueue(),
                                      icon: const Icon(
                                        Icons.play_arrow,
                                        size: 18,
                                      ),
                                      label: const Text('Старт'),
                                    ),
                                    const SizedBox(width: 4),
                                    IconButton.outlined(
                                      tooltip:
                                          'Перевести повторно (перезаписать)',
                                      icon:
                                          const Icon(Icons.refresh, size: 20),
                                      onPressed: _confirmAndRetranslate,
                                    ),
                                  ],
                                ],
                              ),
                              if (p.isRunning ||
                                  p.isPausedOffline ||
                                  p.rateLimitWaitSeconds > 0 ||
                                  p.errorMessage != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Text(
                                    !isThisBook && p.isRunning
                                        ? 'В фоне переводится «${p.activeBookTitle}» — глава ${p.currentChapter}...'
                                        : p.isPausedOffline
                                            ? 'Нет сети — перевод на паузе. Ждём подключение...'
                                            : p.rateLimitWaitSeconds > 0
                                                ? 'Все модели в лимите — ждём квоту: ${_formatWaitTime(p.rateLimitWaitSeconds)}...'
                                                : p.errorMessage != null
                                                    ? 'Ошибка: ${p.errorMessage}'
                                                    : 'Глава ${p.currentChapter} (в очереди ${p.totalChaptersInJob})$modelBadge: '
                                                        'абзацев ${p.translatedParagraphsInChapter}/${p.totalParagraphsInChapter}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: p.errorMessage != null
                                          ? Colors.redAccent
                                          : p.rateLimitWaitSeconds > 0
                                              ? Colors.orangeAccent
                                              : palette.accent,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                    if (_chapters.isNotEmpty)
                      Container(
                        color: palette.background,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Row(
                          children: [
                            IconButton(
                              onPressed: _currentChapterIndex > 0
                                  ? () => _loadChapter(
                                        _currentChapterIndex - 1,
                                        startPage: _lastPageSentinel,
                                      )
                                  : null,
                              icon: Icon(
                                Icons.arrow_back_ios,
                                size: 16,
                                color: palette.text,
                              ),
                            ),
                            Expanded(
                              child: InkWell(
                                onTap: _openTocAndBookmarksSheet,
                                borderRadius: BorderRadius.circular(8),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 8,
                                    horizontal: 6,
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        Icons.toc,
                                        size: 18,
                                        color: palette.accent,
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          '${_currentChapterIndex + 1}. $currentChapterTitle [${_statusLabel(_chapters[_currentChapterIndex].status)}]',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: palette.text,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            IconButton(
                              onPressed:
                                  _currentChapterIndex < _chapters.length - 1
                                      ? () =>
                                          _loadChapter(_currentChapterIndex + 1)
                                      : null,
                              icon: Icon(
                                Icons.arrow_forward_ios,
                                size: 16,
                                color: palette.text,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (_appearance.showOriginal && !_mlKitModelReady)
                      Container(
                        width: double.infinity,
                        color: palette.accent.withOpacity(0.14),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.flash_on,
                              size: 16,
                              color: palette.accent,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Для мгновенной подсветки старых глав скачайте словарь (~30 МБ)',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: palette.text,
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: _downloadingDictInReader
                                  ? null
                                  : _downloadBilingualDictionary,
                              child: _downloadingDictInReader
                                  ? SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: palette.accent,
                                      ),
                                    )
                                  : Text(
                                      'Скачать',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.bold,
                                        color: palette.accent,
                                      ),
                                    ),
                            ),
                          ],
                        ),
                      ),
                    Divider(
                      height: 1,
                      color: palette.secondaryText.withOpacity(0.2),
                    ),
                  ],
                  Expanded(
                    child: _loadingChapter
                        ? Center(
                            child: CircularProgressIndicator(
                              color: palette.accent,
                            ),
                          )
                        : _appearance.pageMode == ReaderPageMode.scroll
                            ? _buildScrollReader(palette)
                            : BookPageView(
                                key: ValueKey(
                                  'book_view_$_currentChapterIndex',
                                ),
                                chapterTitle: currentChapterTitle,
                                paragraphs: _paragraphs,
                                chapterBookmarks: chapterBookmarks,
                                appearance: _appearance,
                                palette: palette,
                                initialPage: _currentPageInChapter,
                                onPageChanged: (page) {
                                  _currentPageInChapter = page;
                                  _scheduleSaveReadingProgress();
                                },
                                onCenterTap: _toggleFullscreenControls,
                                onNextChapter: () {
                                  if (_currentChapterIndex <
                                      _chapters.length - 1) {
                                    _loadChapter(_currentChapterIndex + 1);
                                  }
                                },
                                onPrevChapter: () {
                                  if (_currentChapterIndex > 0) {
                                    _loadChapter(
                                      _currentChapterIndex - 1,
                                      startPage: _lastPageSentinel,
                                    );
                                  }
                                },
                                onTranslateHere: () => _startQueue(
                                  overrideMode: TranslateMode.specificChapter,
                                ),
                                onTranslateSelection:
                                    _showSelectionTranslationSheet,
                                onSaveSelectionToDictionary:
                                    _saveToDictionaryDirectly,
                                onHighlightSelection: _saveHighlightedQuote,
                                onBrightnessDelta: _handleBrightnessDelta,
                                onLookupWordInContext: _lookupWordInContext,
                              ),
                  ),
                ],
              ),
              if (_autoScrollEnabled)
                Positioned(
                  right: 12,
                  bottom: 16,
                  child: Material(
                    color: palette.surface.withOpacity(0.94),
                    elevation: 4,
                    borderRadius: BorderRadius.circular(24),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.slow_motion_video,
                            size: 18,
                            color: palette.accent,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Авто ${_autoScrollSpeed.toStringAsFixed(1)}x',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: palette.text,
                            ),
                          ),
                          const SizedBox(width: 6),
                          InkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: () => _setAutoScroll(false),
                            child: Padding(
                              padding: const EdgeInsets.all(4),
                              child: Icon(
                                Icons.close,
                                size: 16,
                                color: palette.secondaryText,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (_showBrightnessHud)
                Center(
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.brightness_medium,
                            color: Colors.amber,
                            size: 22,
                          ),
                          const SizedBox(width: 10),
                          Text(
                            'Яркость: ${(_currentBrightness * 100).round()}%',
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildScrollReader(ReaderPalette palette) {
    if (_scrollEntries.isEmpty) {
      return Center(
        child: Text(
          'В главе нет текста',
          style: TextStyle(color: palette.secondaryText),
        ),
      );
    }

    final fontFam = _appearance.flutterFontFamily;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragUpdate: (details) {
        final w = MediaQuery.of(context).size.width;
        final h = MediaQuery.of(context).size.height;
        if (details.localPosition.dx < w * 0.16 && h > 0) {
          final delta = -(details.primaryDelta ?? 0) / h;
          _handleBrightnessDelta(delta);
        }
      },
      child: SelectionArea(
        onSelectionChanged: (SelectedContent? content) {
          _scrollSelectedText = content?.plainText ?? '';
        },
        contextMenuBuilder: (context, selectableRegionState) {
          final cleanText = _scrollSelectedText.trim();
          final items = <ContextMenuButtonItem>[
            if (cleanText.isNotEmpty) ...[
              ContextMenuButtonItem(
                label: 'Перевести',
                onPressed: () {
                  selectableRegionState.hideToolbar();
                  _showSelectionTranslationSheet(cleanText);
                },
              ),
              ContextMenuButtonItem(
                label: 'В словарь',
                onPressed: () {
                  selectableRegionState.hideToolbar();
                  _saveToDictionaryDirectly(cleanText);
                },
              ),
              ContextMenuButtonItem(
                label: 'В цитаты',
                onPressed: () {
                  selectableRegionState.hideToolbar();
                  _saveHighlightedQuote(cleanText, 0xFFFFD54F, 0);
                },
              ),
            ],
            ...selectableRegionState.contextMenuButtonItems,
          ];
          return AdaptiveTextSelectionToolbar.buttonItems(
            anchors: selectableRegionState.contextMenuAnchors,
            buttonItems: items,
          );
        },
        child: ListView.builder(
          controller: _scrollController,
          padding: EdgeInsets.fromLTRB(
            _appearance.horizontalMargin,
            18,
            _appearance.horizontalMargin,
            56,
          ),
          itemCount: _scrollEntries.length,
          itemBuilder: (context, index) {
            final entry = _scrollEntries[index];

            if (entry.isChapterHeader) {
              return Padding(
                padding: EdgeInsets.only(
                  top: entry.chapterIndex == _currentChapterIndex ? 0 : 28,
                  bottom: 18,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (entry.chapterIndex != _currentChapterIndex)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Divider(
                          color: palette.secondaryText.withOpacity(0.25),
                        ),
                      ),
                    Text(
                      entry.chapterTitle,
                      style: TextStyle(
                        fontFamily: fontFam,
                        fontSize: _appearance.fontSize + 5,
                        fontWeight: FontWeight.bold,
                        height: 1.3,
                        color: palette.text,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '~${entry.minutesEstimate} мин чтения в главе',
                      style: TextStyle(
                        fontSize: 12,
                        color: palette.secondaryText,
                      ),
                    ),
                  ],
                ),
              );
            }

            final p = entry.paragraph!;
            final hasTranslation = p.isTranslated;
            final translatedStyle = TextStyle(
              fontFamily: fontFam,
              fontSize: _appearance.fontSize,
              height: _appearance.lineHeight,
              color: palette.text,
            );
            final originalStyle = TextStyle(
              fontFamily: fontFam,
              fontSize: (_appearance.fontSize - 3.5).clamp(11.0, 24.0),
              height: 1.38,
              color: palette.secondaryText,
              fontStyle: FontStyle.italic,
            );

            final formattedSrc = _appearance.paragraphIndent
                ? '\u00A0\u00A0\u00A0\u00A0${p.sourceText.trim()}'
                : p.sourceText.trim();

            return Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_appearance.isOriginalOnly)
                    Text(
                      formattedSrc,
                      textAlign: _appearance.textAlign,
                      style: translatedStyle,
                    )
                  else if (hasTranslation && _appearance.showOriginal)
                    _buildScrollInteractiveText(
                      palette: palette,
                      chapterIndex: entry.chapterIndex,
                      paragraph: p,
                      text: p.translatedText!,
                      baseStyle: translatedStyle,
                      isOriginalText: false,
                    )
                  else if (hasTranslation)
                    Text(
                      _appearance.paragraphIndent
                          ? '\u00A0\u00A0\u00A0\u00A0${p.translatedText!.trim()}'
                          : p.translatedText!.trim(),
                      textAlign: _appearance.textAlign,
                      style: translatedStyle,
                    )
                  else
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            formattedSrc,
                            textAlign: _appearance.textAlign,
                            style: TextStyle(
                              fontFamily: fontFam,
                              fontSize: _appearance.fontSize - 1,
                              height: _appearance.lineHeight,
                              color: palette.secondaryText,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: () => _startQueue(
                            overrideMode: TranslateMode.specificChapter,
                          ),
                          child: Text(
                            'Перевести',
                            style: TextStyle(color: palette.accent),
                          ),
                        ),
                      ],
                    ),
                  if (_appearance.showOriginal && hasTranslation) ...[
                    const SizedBox(height: 5),
                    _buildScrollInteractiveText(
                      palette: palette,
                      chapterIndex: entry.chapterIndex,
                      paragraph: p,
                      text: p.sourceText,
                      baseStyle: originalStyle,
                      isOriginalText: true,
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
