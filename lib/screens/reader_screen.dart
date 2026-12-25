import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../db/book_database.dart';
import '../main.dart';
import '../models/book_models.dart';
import '../models/reader_theme_settings.dart';
import '../services/neural_translator_service.dart';
import '../services/offline_translator_service.dart';
import '../services/settings_service.dart';
import '../services/translation_queue.dart';
import '../services/translator_service.dart';
import '../services/tts_service.dart';
import '../utils/highlight_matcher.dart';
import '../utils/text_sentences.dart';
import '../widgets/book_page_view.dart';

class _TtsUnit {
  final int chapterIndex;
  final int paragraphOrder;
  final int start;
  final int end;
  final String text;
  final bool spokenIsOriginal;

  const _TtsUnit({
    required this.chapterIndex,
    required this.paragraphOrder,
    required this.start,
    required this.end,
    required this.text,
    required this.spokenIsOriginal,
  });
}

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

class _ReaderScreenState extends State<ReaderScreen>
    with WidgetsBindingObserver {
  static const int _lastPageSentinel = -1;
  static const MethodChannel _volumeKeyChannel =
      MethodChannel('transreader/volume_keys');

  static const List<int> _highlightPalette = [
    0xFFFFD54F, // жёлтый
    0xFF81C784, // зелёный
    0xFF64B5F6, // голубой
    0xFFF06292, // розовый
  ];

  List<Chapter> _chapters = [];
  List<ParagraphItem> _paragraphs = [];
  int _paragraphsChapterIndex = -1;
  List<BookBookmark> _bookmarks = [];

  // Бесшовный поток глав для режима прокрутки
  final Map<int, List<ParagraphItem>> _loadedScrollChapters = {};
  List<_ScrollStreamEntry> _scrollEntries = [];
  bool _loadingAdjacentChapter = false;

  int _currentChapterIndex = 0;
  int _currentPageInChapter = 0;
  double _currentScrollOffset = 0.0;

  // Якорь позиции чтения: не зависит от режима (прокрутка/страницы).
  // -1 означает «ещё не известен» (старые сохранения, только pageIndex).
  int _anchorParagraphOrder = -1;
  double _anchorParagraphFraction = 0.0;

  // Ключи элементов потока прокрутки — нужны для точного отслеживания
  // видимого абзаца и перехода к нему.
  final Map<String, GlobalKey> _scrollEntryKeys = {};
  final GlobalKey _scrollViewportKey = GlobalKey();
  bool _isRestoringScrollPosition = false;
  bool _scrollTapHandled = false;
  DateTime? _scrollTapDownTime;
  Offset? _scrollTapDownPos;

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

  // Статистика чтения
  Timer? _readingTimer;
  DateTime _lastReadingTick = DateTime.now();
  bool _isReadingSessionActive = true;
  int _pendingReadingSeconds = 0;
  int _pendingReadingPages = 0;
  int? _lastCountedPage;
  int? _lastCountedChapter;
  double _lastPagingScrollOffset = 0.0;
  double _scrollDistanceForPaging = 0.0;

  // Озвучка (TTS)
  final TtsService _ttsService = TtsService();
  bool _ttsPlaying = false;
  int _ttsSession = 0;
  _TtsUnit? _ttsCurrentUnit;
  double _ttsSpeed = 1.0;
  String _ttsVoiceLocale = '';
  String _ttsVoiceName = '';
  bool _ttsFollow = true;
  bool _ttsAutoNext = true;
  List<TtsVoiceOption> _ttsVoices = [];
  bool _ttsVoicesLoading = false;
  int? _ttsActiveChapter;
  int? _ttsActiveOrder;
  bool _ttsActiveIsOriginal = false;
  int? _ttsActiveStart;
  int? _ttsActiveEnd;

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
    WidgetsBinding.instance.addObserver(this);
    _settings = widget.initialSettings;
    _currentChapterIndex = widget.book.lastChapterIndex;
    _currentPageInChapter = widget.book.lastPageIndex;
    _currentScrollOffset = widget.book.lastScrollOffset;
    _anchorParagraphOrder = widget.book.lastParagraphOrder;
    _anchorParagraphFraction = widget.book.lastParagraphFraction;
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
    _lastReadingTick = DateTime.now();
    _readingTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      _onReadingTick();
    });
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
    if (!_isRestoringScrollPosition &&
        _appearance.pageMode == ReaderPageMode.scroll &&
        !_loadingChapter) {
      _captureScrollAnchor();
      final delta = (_scrollController.offset - _lastPagingScrollOffset).abs();
      if (delta > 0 && delta < pos.viewportDimension * 3) {
        _scrollDistanceForPaging += delta;
        if (pos.viewportDimension > 0 &&
            _scrollDistanceForPaging >= pos.viewportDimension) {
          _pendingReadingPages++;
          _scrollDistanceForPaging -= pos.viewportDimension;
        }
      }
    }
    _lastPagingScrollOffset = _scrollController.offset;
    _scheduleSaveReadingProgress();

    if (!_isRestoringScrollPosition &&
        _appearance.pageMode == ReaderPageMode.scroll &&
        !_loadingChapter) {
      if (pos.maxScrollExtent > 0 &&
          pos.pixels >= pos.maxScrollExtent - 260.0) {
        _appendNextChapterToScrollStream();
      } else if (pos.pixels <= 140.0) {
        _prependPreviousChapterToScrollStream();
      }
    }
  }

  /// Определяет абзац, находящийся сейчас вверху экрана в режиме прокрутки,
  /// и сохраняет его как якорь позиции чтения.
  void _captureScrollAnchor() {
    if (_appearance.pageMode != ReaderPageMode.scroll) return;
    if (_loadingChapter || _isRestoringScrollPosition) return;
    final viewportCtx = _scrollViewportKey.currentContext;
    final viewportBox = viewportCtx?.findRenderObject() as RenderBox?;
    if (viewportBox == null || !viewportBox.hasSize) return;
    final viewportTop = viewportBox.localToGlobal(Offset.zero).dy;
    final viewportBottom = viewportTop + viewportBox.size.height;

    int? bestChapter;
    int? bestOrder;
    double bestFraction = 0.0;
    double bestTop = double.infinity;

    for (final entry in _scrollEntries) {
      if (entry.isChapterHeader) continue;
      final p = entry.paragraph!;
      final key = _scrollEntryKeys['${entry.chapterIndex}:${p.orderIndex}'];
      final box = key?.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      final height = box.size.height;
      final bottom = top + height;
      if (bottom <= viewportTop + 2.0) continue;
      if (top >= viewportBottom) continue;
      if (top < bestTop) {
        bestTop = top;
        bestChapter = entry.chapterIndex;
        bestOrder = p.orderIndex;
        bestFraction = height > 0
            ? ((viewportTop - top) / height).clamp(0.0, 1.0)
            : 0.0;
      }
    }

    if (bestChapter == null || bestOrder == null) return;
    _anchorParagraphOrder = bestOrder;
    _anchorParagraphFraction = bestFraction;
    if (_currentChapterIndex != bestChapter) {
      _currentChapterIndex = bestChapter;
      if (mounted) setState(() {});
    }
  }

  GlobalKey _scrollEntryKeyFor(_ScrollStreamEntry entry) {
    final id = entry.isChapterHeader
        ? '${entry.chapterIndex}:h'
        : '${entry.chapterIndex}:${entry.paragraph!.orderIndex}';
    return _scrollEntryKeys.putIfAbsent(id, () => GlobalKey());
  }

  double _measureTextHeight(String text, TextStyle style) {
    final width = (MediaQuery.of(context).size.width -
            _appearance.horizontalMargin * 2)
        .clamp(120.0, 4000.0);
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: width);
    return tp.height;
  }

  double _estimateScrollEntryHeight(_ScrollStreamEntry entry) {
    final fontFam = _appearance.flutterFontFamily;
    if (entry.isChapterHeader) {
      final isCurrent = entry.chapterIndex == _currentChapterIndex;
      double h = (isCurrent ? 0.0 : 28.0) + 18.0;
      if (!isCurrent) h += 16.0 + 16.0;
      h += _measureTextHeight(
        entry.chapterTitle,
        TextStyle(
          fontFamily: fontFam,
          fontSize: _appearance.fontSize + 5,
          fontWeight: FontWeight.bold,
          height: 1.3,
        ),
      );
      h += 4.0;
      h += _measureTextHeight(
        '~${entry.minutesEstimate} мин чтения в главе',
        const TextStyle(fontSize: 12, height: 1.35),
      );
      return h;
    }

    final p = entry.paragraph!;
    final translatedStyle = TextStyle(
      fontFamily: fontFam,
      fontSize: _appearance.fontSize,
      height: _appearance.lineHeight,
    );
    final originalStyle = TextStyle(
      fontFamily: fontFam,
      fontSize: (_appearance.fontSize - 3.5).clamp(11.0, 24.0),
      height: 1.38,
      fontStyle: FontStyle.italic,
    );
    String fmt(String t) => _appearance.paragraphIndent
        ? '\u00A0\u00A0\u00A0\u00A0${t.trim()}'
        : t.trim();

    double h = 12.0;
    if (_appearance.isOriginalOnly) {
      h += _measureTextHeight(fmt(p.sourceText), translatedStyle);
    } else if (p.isTranslated) {
      h += _measureTextHeight(fmt(p.translatedText!), translatedStyle);
      if (_appearance.showOriginal) {
        h += 5.0;
        h += _measureTextHeight(fmt(p.sourceText), originalStyle);
      }
    } else {
      final srcHeight = _measureTextHeight(
        fmt(p.sourceText),
        TextStyle(
          fontFamily: fontFam,
          fontSize: _appearance.fontSize - 1,
          height: _appearance.lineHeight,
        ),
      );
      h += srcHeight > 48.0 ? srcHeight : 48.0;
    }
    return h;
  }

  double _estimateScrollOffsetForEntry(int entryIndex) {
    double offset = 18.0; // верхний padding ListView
    for (int i = 0; i < entryIndex && i < _scrollEntries.length; i++) {
      offset += _estimateScrollEntryHeight(_scrollEntries[i]);
    }
    return offset;
  }

  double? _measurementCorrection(double targetOffset) {
    if (!_scrollController.hasClients) return null;
    final viewportBox =
        _scrollViewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (viewportBox == null || !viewportBox.hasSize) return null;
    final viewTop = viewportBox.localToGlobal(Offset.zero).dy;
    final currentOffset = _scrollController.offset;
    for (int i = 0; i < _scrollEntries.length; i++) {
      final entry = _scrollEntries[i];
      if (entry.isChapterHeader) continue;
      final key = _scrollEntryKeys[
          '${entry.chapterIndex}:${entry.paragraph!.orderIndex}'];
      final box = key?.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final actualTop =
          box.localToGlobal(Offset.zero).dy - viewTop + currentOffset;
      final estimatedTop = _estimateScrollOffsetForEntry(i);
      final error = actualTop - estimatedTop;
      return targetOffset - error;
    }
    return null;
  }

  /// Переход к абзацу [orderIndex] главы [chapterIndex] в режиме прокрутки.
  /// Сначала оценивает смещение, затем уточняет по фактически построенным
  /// элементам — без новых зависимостей и с точностью до пикселя.
  void _jumpToScrollParagraph(
    int chapterIndex,
    int orderIndex,
    double fraction,
  ) {
    final entryIndex = _scrollEntries.indexWhere(
      (e) =>
          !e.isChapterHeader &&
          e.chapterIndex == chapterIndex &&
          e.paragraph!.orderIndex == orderIndex,
    );
    if (entryIndex < 0) {
      _isRestoringScrollPosition = false;
      return;
    }
    final key = _scrollEntryKeys['$chapterIndex:$orderIndex'];
    int attempts = 0;

    void tryJump() {
      if (!mounted || !_scrollController.hasClients) {
        _isRestoringScrollPosition = false;
        return;
      }
      final pos = _scrollController.position;
      final viewportBox =
          _scrollViewportKey.currentContext?.findRenderObject() as RenderBox?;
      final box = key?.currentContext?.findRenderObject() as RenderBox?;
      if (box != null &&
          box.hasSize &&
          viewportBox != null &&
          viewportBox.hasSize) {
        final viewTop = viewportBox.localToGlobal(Offset.zero).dy;
        final boxTop = box.localToGlobal(Offset.zero).dy;
        final target = (pos.pixels +
                (boxTop - viewTop) +
                fraction.clamp(0.0, 1.0) * box.size.height)
            .clamp(0.0, pos.maxScrollExtent);
        _scrollController.jumpTo(target);
        _currentScrollOffset = target;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _isRestoringScrollPosition = false;
          _captureScrollAnchor();
        });
        return;
      }
      if (attempts >= 4) {
        _isRestoringScrollPosition = false;
        return;
      }
      attempts++;
      final estimate = _estimateScrollOffsetForEntry(entryIndex) -
          fraction.clamp(0.0, 1.0) *
              _estimateScrollEntryHeight(_scrollEntries[entryIndex]);
      final corrected = _measurementCorrection(estimate) ?? estimate;
      _scrollController.jumpTo(corrected.clamp(0.0, pos.maxScrollExtent));
      WidgetsBinding.instance.addPostFrameCallback((_) => tryJump());
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => tryJump());
  }

  void _applySystemBars({required bool visible}) {
    SystemChrome.setEnabledSystemUIMode(
      visible ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky,
    );
  }

  void _toggleFullscreenControls() {
    if (_appearance.pageMode == ReaderPageMode.scroll) {
      _captureScrollAnchor();
    }
    final show = !_showControls;
    setState(() => _showControls = show);
    _applySystemBars(visible: show);
  }

  void _scrollByFraction(double fraction) {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final target = (pos.pixels + pos.viewportDimension * fraction)
        .clamp(0.0, pos.maxScrollExtent);
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  void _handleScrollTapUp(Offset localPosition, Size size) {
    final dx = localPosition.dx;
    if (dx < size.width * 0.18) {
      _scrollByFraction(-0.82);
    } else if (dx > size.width * 0.82) {
      _scrollByFraction(0.82);
    } else {
      _toggleFullscreenControls();
    }
  }

  void _scheduleSaveReadingProgress() {
    _saveProgressDebounce?.cancel();
    _saveProgressDebounce = Timer(const Duration(milliseconds: 450), () {
      _persistReadingProgressNow();
    });
  }

  Future<void> _persistReadingProgressNow({bool captureAnchor = true}) async {
    final isScroll = _appearance.pageMode == ReaderPageMode.scroll;
    if (captureAnchor && isScroll) {
      _captureScrollAnchor();
    }
    final safePage =
        _currentPageInChapter < 0 ? 0 : _currentPageInChapter;
    await BookDatabase.instance.updateBookReadingProgress(
      bookId: widget.book.id,
      chapterIndex: _currentChapterIndex,
      pageIndex: isScroll ? 0 : safePage,
      scrollOffset: _currentScrollOffset,
      paragraphOrder:
          _anchorParagraphOrder >= 0 ? _anchorParagraphOrder : null,
      paragraphFraction:
          _anchorParagraphFraction.clamp(0.0, 1.0).toDouble(),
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
    final prefs = await SharedPreferences.getInstance();
    _ttsSpeed = (prefs.getDouble('tts_speed') ?? 1.0).clamp(0.5, 2.0).toDouble();
    _ttsVoiceLocale = prefs.getString('tts_voice_locale') ?? '';
    _ttsVoiceName = prefs.getString('tts_voice_name') ?? '';
    _ttsFollow = prefs.getBool('tts_follow') ?? true;
    _ttsAutoNext = prefs.getBool('tts_auto_next') ?? true;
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
    final startOrder = freshBook?.lastParagraphOrder ??
        widget.book.lastParagraphOrder;
    final startFraction = freshBook?.lastParagraphFraction ??
        widget.book.lastParagraphFraction;
    final legacy = startOrder < 0;

    await _loadChapter(
      startChapter,
      startPage: legacy ? startPage : 0,
      startScrollOffset: legacy ? startScroll : null,
      anchorOrder: legacy ? null : startOrder,
      anchorFraction: legacy ? null : startFraction,
      saveProgress: false,
    );
  }

  Future<void> _refreshBookmarks() async {
    final list = await BookDatabase.instance.getBookmarksForBook(widget.book.id);
    if (mounted) {
      setState(() => _bookmarks = list);
    }
  }

  List<ParagraphItem> _itemsForChapter(int chapterIndex) {
    final loaded = _loadedScrollChapters[chapterIndex];
    if (loaded != null) return loaded;
    if (_paragraphsChapterIndex == chapterIndex) return _paragraphs;
    return const [];
  }

  String _chapterTitleAt(int chapterIndex) {
    if (chapterIndex >= 0 && chapterIndex < _chapters.length) {
      return _chapters[chapterIndex].title;
    }
    return 'Глава ${chapterIndex + 1}';
  }

  double get _overallProgress {
    if (_chapters.isEmpty) return 0.0;
    final items = _itemsForChapter(_currentChapterIndex);
    double intra = 0.0;
    if (items.isNotEmpty) {
      final order = _anchorParagraphOrder < 0 ? 0 : _anchorParagraphOrder;
      intra = ((order + _anchorParagraphFraction) / items.length)
          .clamp(0.0, 1.0);
    }
    return ((_currentChapterIndex + intra) / _chapters.length)
        .clamp(0.0, 1.0);
  }

  List<HighlightRange> _scrollHighlightRanges(
    String formatted,
    ReaderPalette palette,
    int chapterIndex,
    int paragraphOrder,
  ) {
    return HighlightMatcher.findRanges(
      text: formatted,
      bookmarks: _bookmarks
          .where((b) => b.chapterIndex == chapterIndex)
          .toList(),
      paragraphOrder: paragraphOrder,
      opacity: palette.brightness == Brightness.dark ? 0.32 : 0.48,
    );
  }

  Widget _scrollPlainText({
    required String rawText,
    required ReaderPalette palette,
    required int chapterIndex,
    required int paragraphOrder,
    required TextStyle style,
    required bool isOriginalText,
  }) {
    final formatted = _appearance.paragraphIndent
        ? '\u00A0\u00A0\u00A0\u00A0${rawText.trim()}'
        : rawText.trim();
    final savedRanges = _scrollHighlightRanges(
      formatted,
      palette,
      chapterIndex,
      paragraphOrder,
    );
    final ttsRange = _ttsRangeFor(
      chapterIndex: chapterIndex,
      paragraphOrder: paragraphOrder,
      isOriginalText: isOriginalText,
      formatted: formatted,
      color: palette.accent.withOpacity(0.35),
    );
    final ranges = HighlightMatcher.mergeWithPriority(savedRanges, ttsRange);
    if (ranges.isEmpty) {
      return Text(
        formatted,
        textAlign: _appearance.textAlign,
        style: style,
      );
    }
    return Text.rich(
      TextSpan(
        style: style,
        children: HighlightMatcher.buildSpans(formatted, ranges),
      ),
      textAlign: _appearance.textAlign,
    );
  }

  ParagraphItem? _paragraphAtAnchor() {
    final items = _itemsForChapter(_currentChapterIndex);
    if (items.isEmpty) return null;
    if (_anchorParagraphOrder >= 0) {
      for (final p in items) {
        if (p.orderIndex == _anchorParagraphOrder) return p;
      }
      if (_anchorParagraphOrder < items.length) {
        return items[_anchorParagraphOrder];
      }
    }
    return items.first;
  }

  String _normalizeForMatch(String s) {
    return s.toLowerCase().replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Ищет загруженный абзац, содержащий выделенную цитату.
  ({int chapterIndex, int paragraphOrder})? _locateQuote(String quote) {
    final target = _normalizeForMatch(quote);
    if (target.length < 2) return null;

    final prefixes = <String>[
      target,
      if (target.length > 60) target.substring(0, 60),
      if (target.length > 24) target.substring(0, 24),
    ];

    final chapterIndices = <int>{
      ..._loadedScrollChapters.keys,
      if (_paragraphsChapterIndex >= 0) _paragraphsChapterIndex,
      _currentChapterIndex,
    };

    for (final prefix in prefixes) {
      if (prefix.length < 2) continue;
      for (final ch in chapterIndices) {
        for (final p in _itemsForChapter(ch)) {
          final candidates = [p.translatedText ?? '', p.sourceText];
          for (final text in candidates) {
            if (text.isEmpty) continue;
            if (_normalizeForMatch(text).contains(prefix)) {
              return (chapterIndex: ch, paragraphOrder: p.orderIndex);
            }
          }
        }
      }
    }
    return null;
  }

  Future<void> _addQuickBookmark() async {
    if (_appearance.pageMode == ReaderPageMode.scroll) {
      _captureScrollAnchor();
    }
    final chapterTitle = _chapterTitleAt(_currentChapterIndex);
    final anchorParagraph = _paragraphAtAnchor();
    final preview = anchorParagraph != null
        ? (anchorParagraph.translatedText ?? anchorParagraph.sourceText)
        : chapterTitle;

    await BookDatabase.instance.addBookmark(
      BookBookmark(
        bookId: widget.book.id,
        chapterIndex: _currentChapterIndex,
        chapterTitle: chapterTitle,
        pageIndex: _currentPageInChapter < 0 ? 0 : _currentPageInChapter,
        paragraphOrder: _anchorParagraphOrder >= 0
            ? _anchorParagraphOrder
            : (anchorParagraph?.orderIndex ?? 0),
        quoteText: preview.length > 110
            ? '${preview.substring(0, 110)}...'
            : preview,
        noteText: '',
        colorHex: 0xFFD98A3C,
        createdAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await _refreshBookmarks();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        duration: Duration(seconds: 2),
        content: Text('Закладка сохранена в заметках'),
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

    final loc = _locateQuote(clean);
    final chapterIndex = loc?.chapterIndex ?? _currentChapterIndex;
    final paragraphOrder =
        loc?.paragraphOrder ?? (_anchorParagraphOrder >= 0 ? _anchorParagraphOrder : 0);
    final chapterTitle = _chapterTitleAt(chapterIndex);
    final normalized = _normalizeForMatch(clean);

    final existing = _bookmarks
        .where(
          (b) =>
              b.chapterIndex == chapterIndex &&
              _normalizeForMatch(b.quoteText) == normalized,
        )
        .toList();

    if (existing.isNotEmpty) {
      await BookDatabase.instance.updateBookmark(
        existing.first.copyWith(colorHex: colorHex),
      );
    } else {
      await BookDatabase.instance.addBookmark(
        BookBookmark(
          bookId: widget.book.id,
          chapterIndex: chapterIndex,
          chapterTitle: chapterTitle,
          pageIndex: pageIdx,
          paragraphOrder: paragraphOrder,
          quoteText: clean,
          noteText: '',
          colorHex: colorHex,
          createdAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
    await _refreshBookmarks();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        duration: Duration(seconds: 2),
        content: Text('Выделено и сохранено в заметках'),
      ),
    );
  }

  Future<void> _openNoteEditor({
    BookBookmark? existing,
    String? quote,
    int? pageIndex,
  }) async {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    final initialQuote = (existing?.quoteText ?? quote ?? '').trim();
    if (initialQuote.isEmpty) return;

    final noteCtrl = TextEditingController(text: existing?.noteText ?? '');
    int selectedColor = existing?.colorHex ?? _highlightPalette.first;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            return Padding(
              padding: EdgeInsets.fromLTRB(
                20,
                16,
                20,
                MediaQuery.of(ctx).viewInsets.bottom + 20,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        existing == null
                            ? Icons.note_add_outlined
                            : Icons.edit_note,
                        color: palette.accent,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        existing == null ? 'Новая заметка' : 'Заметка',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: palette.text,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    constraints: const BoxConstraints(maxHeight: 140),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: palette.background,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: SingleChildScrollView(
                      child: Text(
                        initialQuote,
                        style: TextStyle(
                          fontSize: 14,
                          fontStyle: FontStyle.italic,
                          color: palette.secondaryText,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Цвет выделения',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: palette.secondaryText,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: _highlightPalette.map((hex) {
                      final isSelected = hex == selectedColor;
                      return Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(20),
                          onTap: () =>
                              setModalState(() => selectedColor = hex),
                          child: Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: Color(hex),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: isSelected
                                    ? palette.text
                                    : Colors.transparent,
                                width: 2.5,
                              ),
                            ),
                            child: isSelected
                                ? const Icon(
                                    Icons.check,
                                    size: 18,
                                    color: Colors.black87,
                                  )
                                : null,
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: noteCtrl,
                    maxLines: 4,
                    minLines: 2,
                    autofocus: existing == null && quote != null,
                    style: TextStyle(color: palette.text, fontSize: 15),
                    decoration: InputDecoration(
                      hintText: 'Текст заметки (необязательно)...',
                      hintStyle: TextStyle(color: palette.secondaryText),
                      filled: true,
                      fillColor: palette.background,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      if (existing != null) ...[
                        OutlinedButton.icon(
                          onPressed: () async {
                            if (existing.id != null) {
                              await BookDatabase.instance
                                  .deleteBookmark(existing.id!);
                              await _refreshBookmarks();
                            }
                            if (ctx.mounted) Navigator.of(ctx).pop();
                          },
                          icon: const Icon(
                            Icons.delete_outline,
                            size: 18,
                            color: Colors.redAccent,
                          ),
                          label: const Text(
                            'Удалить',
                            style: TextStyle(color: Colors.redAccent),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ],
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () async {
                            final noteText = noteCtrl.text.trim();
                            if (existing != null) {
                              final loc = _locateQuote(initialQuote);
                              await BookDatabase.instance.updateBookmark(
                                existing.copyWith(
                                  noteText: noteText,
                                  colorHex: selectedColor,
                                  paragraphOrder: existing.paragraphOrder >= 0
                                      ? existing.paragraphOrder
                                      : (loc?.paragraphOrder ?? -1),
                                ),
                              );
                            } else {
                              final loc = _locateQuote(initialQuote);
                              final chapterIndex =
                                  loc?.chapterIndex ?? _currentChapterIndex;
                              final paragraphOrder = loc?.paragraphOrder ??
                                  (_anchorParagraphOrder >= 0
                                      ? _anchorParagraphOrder
                                      : 0);
                              await BookDatabase.instance.addBookmark(
                                BookBookmark(
                                  bookId: widget.book.id,
                                  chapterIndex: chapterIndex,
                                  chapterTitle: _chapterTitleAt(chapterIndex),
                                  pageIndex: pageIndex ??
                                      (_currentPageInChapter < 0
                                          ? 0
                                          : _currentPageInChapter),
                                  paragraphOrder: paragraphOrder,
                                  quoteText: initialQuote,
                                  noteText: noteText,
                                  colorHex: selectedColor,
                                  createdAt: DateTime.now()
                                      .millisecondsSinceEpoch,
                                ),
                              );
                            }
                            await _refreshBookmarks();
                            if (ctx.mounted) Navigator.of(ctx).pop();
                            if (mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  duration: Duration(seconds: 2),
                                  content: Text('Сохранено в заметках'),
                                ),
                              );
                            }
                          },
                          icon: const Icon(Icons.check, size: 18),
                          label: const Text('Сохранить'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        );
      },
    );
    noteCtrl.dispose();
  }

  void _jumpToBookmark(BookBookmark b) {
    _loadChapter(
      b.chapterIndex,
      startPage: b.pageIndex,
      anchorOrder: b.paragraphOrder >= 0 ? b.paragraphOrder : null,
      anchorFraction: 0.0,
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

  // ---------------------------------------------------------------------------
  // Озвучка (TTS)
  // ---------------------------------------------------------------------------

  void _showReaderSnack(String message) {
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

  String _defaultTtsLocale() {
    if (_appearance.isOriginalOnly) {
      final items = _itemsForChapter(_currentChapterIndex);
      final sample = items.isNotEmpty
          ? items.first.sourceText
          : (_paragraphs.isNotEmpty ? _paragraphs.first.sourceText : '');
      return RegExp(r'[а-яА-ЯёЁ]').hasMatch(sample) ? 'ru-RU' : 'en-US';
    }
    final lower = _settings.targetLanguage.toLowerCase();
    const map = {
      'russian': 'ru-RU',
      'english': 'en-US',
      'ukrain': 'uk-UA',
      'german': 'de-DE',
      'french': 'fr-FR',
      'spanish': 'es-ES',
      'italian': 'it-IT',
      'portug': 'pt-PT',
      'polish': 'pl-PL',
      'czech': 'cs-CZ',
      'dutch': 'nl-NL',
      'turkish': 'tr-TR',
      'japanese': 'ja-JP',
      'korean': 'ko-KR',
      'chinese': 'zh-CN',
      'arabic': 'ar-SA',
      'hindi': 'hi-IN',
    };
    for (final entry in map.entries) {
      if (lower.contains(entry.key)) return entry.value;
    }
    return 'ru-RU';
  }

  Future<void> _applyTtsSettings() async {
    final locale =
        _ttsVoiceLocale.isNotEmpty ? _ttsVoiceLocale : _defaultTtsLocale();
    await _ttsService.configure(
      speedMultiplier: _ttsSpeed,
      locale: locale,
      voiceName: _ttsVoiceName,
    );
  }

  Future<void> _saveTtsPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('tts_speed', _ttsSpeed);
    await prefs.setString('tts_voice_locale', _ttsVoiceLocale);
    await prefs.setString('tts_voice_name', _ttsVoiceName);
    await prefs.setBool('tts_follow', _ttsFollow);
    await prefs.setBool('tts_auto_next', _ttsAutoNext);
  }

  Future<List<_TtsUnit>> _buildTtsUnits(int chapterIndex) async {
    var items = _itemsForChapter(chapterIndex);
    if (items.isEmpty) {
      items = await BookDatabase.instance.getChapterParagraphs(
        widget.book.id,
        chapterIndex,
      );
    }
    final units = <_TtsUnit>[];
    for (final p in items) {
      String raw;
      bool isOriginal;
      if (_appearance.isOriginalOnly || !p.isTranslated) {
        raw = p.sourceText;
        isOriginal = true;
      } else {
        raw = p.translatedText!;
        isOriginal = false;
      }
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      for (final range in splitSentences(trimmed)) {
        final part = trimmed.substring(range.start, range.end).trim();
        if (part.isEmpty) continue;
        units.add(
          _TtsUnit(
            chapterIndex: chapterIndex,
            paragraphOrder: p.orderIndex,
            start: range.start,
            end: range.end,
            text: part,
            spokenIsOriginal: isOriginal,
          ),
        );
      }
    }
    return units;
  }

  Future<void> _startTtsFromCurrent() async {
    if (_chapters.isEmpty) return;
    if (_appearance.pageMode == ReaderPageMode.scroll) {
      _captureScrollAnchor();
    }
    final chapter = _currentChapterIndex;
    final startOrder =
        _anchorParagraphOrder >= 0 ? _anchorParagraphOrder : 0;
    try {
      await _applyTtsSettings();
    } catch (_) {}
    final session = ++_ttsSession;
    _ttsCurrentUnit = null;
    if (!mounted) return;
    setState(() => _ttsPlaying = true);
    _runTtsLoop(session, chapter, startOrder);
  }

  Future<void> _resumeTts() async {
    final unit = _ttsCurrentUnit;
    if (unit == null) {
      await _startTtsFromCurrent();
      return;
    }
    try {
      await _applyTtsSettings();
    } catch (_) {}
    final session = ++_ttsSession;
    if (!mounted) return;
    setState(() => _ttsPlaying = true);
    _runTtsLoop(session, unit.chapterIndex, unit.paragraphOrder);
  }

  Future<void> _pauseTts() async {
    _ttsSession++;
    await _ttsService.stop();
    if (!mounted) return;
    setState(() => _ttsPlaying = false);
  }

  Future<void> _stopTts() async {
    _ttsSession++;
    await _ttsService.stop();
    if (!mounted) return;
    setState(() {
      _ttsPlaying = false;
      _ttsCurrentUnit = null;
      _ttsActiveChapter = null;
      _ttsActiveOrder = null;
      _ttsActiveStart = null;
      _ttsActiveEnd = null;
      _ttsActiveIsOriginal = false;
    });
  }

  Future<void> _finishTts(String? message) async {
    if (!mounted) return;
    setState(() {
      _ttsPlaying = false;
      _ttsCurrentUnit = null;
      _ttsActiveChapter = null;
      _ttsActiveOrder = null;
      _ttsActiveStart = null;
      _ttsActiveEnd = null;
      _ttsActiveIsOriginal = false;
    });
    if (message != null) _showReaderSnack(message);
  }

  Future<void> _runTtsLoop(
    int session,
    int startChapter,
    int startOrder,
  ) async {
    int chapter = startChapter;
    int order = startOrder;
    while (session == _ttsSession && mounted) {
      if (chapter < 0 || chapter >= _chapters.length) {
        if (session == _ttsSession) {
          await _finishTts('Книга прочитана до конца');
        }
        return;
      }
      final units = await _buildTtsUnits(chapter);
      if (session != _ttsSession || !mounted) return;
      if (units.isEmpty) {
        if (_ttsAutoNext && chapter + 1 < _chapters.length) {
          chapter++;
          order = 0;
          continue;
        }
        await _finishTts('В этой главе нет текста для озвучки');
        return;
      }
      final startIdx = units.indexWhere((u) => u.paragraphOrder >= order);
      if (startIdx < 0) {
        if (_ttsAutoNext && chapter + 1 < _chapters.length) {
          chapter++;
          order = 0;
          continue;
        }
        await _finishTts('Глава закончилась');
        return;
      }
      for (int i = startIdx; i < units.length; i++) {
        if (session != _ttsSession || !mounted) return;
        final unit = units[i];
        _ttsCurrentUnit = unit;
        await _onTtsUnitStarted(unit);
        if (session != _ttsSession || !mounted) return;
        final result = await _ttsService.speak(unit.text);
        if (session != _ttsSession || !mounted) return;
        if (result != 1) {
          if (mounted) setState(() => _ttsPlaying = false);
          return;
        }
      }
      if (!_ttsAutoNext) {
        await _finishTts('Глава окончена');
        return;
      }
      chapter++;
      order = 0;
    }
  }

  Future<void> _onTtsUnitStarted(_TtsUnit unit) async {
    if (!mounted) return;
    setState(() {
      _ttsActiveChapter = unit.chapterIndex;
      _ttsActiveOrder = unit.paragraphOrder;
      _ttsActiveIsOriginal = unit.spokenIsOriginal;
      _ttsActiveStart = unit.start;
      _ttsActiveEnd = unit.end;
    });
    if (!_ttsFollow) return;

    if (_appearance.pageMode == ReaderPageMode.scroll) {
      final loaded = _loadedScrollChapters.containsKey(unit.chapterIndex);
      if (!loaded) {
        await _loadChapter(
          unit.chapterIndex,
          anchorOrder: unit.paragraphOrder,
          anchorFraction: 0.0,
          saveProgress: false,
        );
        return;
      }
      _anchorParagraphOrder = unit.paragraphOrder;
      _anchorParagraphFraction = 0.0;
      if (_currentChapterIndex != unit.chapterIndex) {
        _currentChapterIndex = unit.chapterIndex;
        if (mounted) setState(() {});
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_ttsActiveChapter == unit.chapterIndex &&
            _ttsActiveOrder == unit.paragraphOrder) {
          _ensureTtsParagraphVisible(unit.chapterIndex, unit.paragraphOrder);
        }
      });
    } else {
      if (unit.chapterIndex != _currentChapterIndex) {
        await _loadChapter(
          unit.chapterIndex,
          anchorOrder: unit.paragraphOrder,
          anchorFraction: 0.0,
          saveProgress: false,
        );
      } else if (_anchorParagraphOrder != unit.paragraphOrder) {
        setState(() {
          _anchorParagraphOrder = unit.paragraphOrder;
          _anchorParagraphFraction = 0.0;
        });
      }
    }
  }

  void _ensureTtsParagraphVisible(int chapter, int order) {
    if (_appearance.pageMode != ReaderPageMode.scroll) return;
    if (!_scrollController.hasClients) return;
    final key = _scrollEntryKeys['$chapter:$order'];
    final viewportBox =
        _scrollViewportKey.currentContext?.findRenderObject() as RenderBox?;
    final box = key?.currentContext?.findRenderObject() as RenderBox?;
    if (viewportBox == null || !viewportBox.hasSize) return;
    if (box == null || !box.hasSize) {
      _jumpToScrollParagraph(chapter, order, 0.0);
      return;
    }
    final viewTop = viewportBox.localToGlobal(Offset.zero).dy;
    final viewBottom = viewTop + viewportBox.size.height;
    final top = box.localToGlobal(Offset.zero).dy;
    final bottom = top + box.size.height;
    if (top >= viewTop + 8 && bottom <= viewBottom - 96) return;
    final pos = _scrollController.position;
    final target = (pos.pixels + (top - viewTop) - 28)
        .clamp(0.0, pos.maxScrollExtent);
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeInOut,
    );
  }

  HighlightRange? _ttsRangeFor({
    required int chapterIndex,
    required int paragraphOrder,
    required bool isOriginalText,
    required String formatted,
    required Color color,
  }) {
    if (_ttsActiveChapter != chapterIndex ||
        _ttsActiveOrder != paragraphOrder ||
        _ttsActiveIsOriginal != isOriginalText) {
      return null;
    }
    final start = _ttsActiveStart;
    final end = _ttsActiveEnd;
    if (start == null || end == null) return null;
    final prefix = _appearance.paragraphIndent ? 4 : 0;
    final s = (prefix + start).clamp(0, formatted.length).toInt();
    final e = (prefix + end).clamp(0, formatted.length).toInt();
    if (e <= s) return null;
    return HighlightRange(start: s, end: e, color: color);
  }

  Widget _buildTtsBar(ReaderPalette palette) {
    final unit = _ttsCurrentUnit;
    final title = unit != null ? _chapterTitleAt(unit.chapterIndex) : 'Озвучка';
    final preview = unit?.text ?? '';
    final bottomOffset =
        (_appearance.pageMode == ReaderPageMode.scroll && !_loadingChapter)
            ? 46.0
            : 12.0;
    return Positioned(
      left: 10,
      right: 10,
      bottom: bottomOffset,
      child: Material(
        color: palette.surface.withOpacity(0.96),
        elevation: 6,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Row(
            children: [
              IconButton(
                tooltip: _ttsPlaying ? 'Пауза' : 'Продолжить',
                icon: Icon(
                  _ttsPlaying
                      ? Icons.pause_circle_filled
                      : Icons.play_circle_fill,
                  color: palette.accent,
                  size: 32,
                ),
                onPressed: () {
                  if (_ttsPlaying) {
                    _pauseTts();
                  } else {
                    _resumeTts();
                  }
                },
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: palette.secondaryText,
                      ),
                    ),
                    Text(
                      preview.isEmpty
                          ? (_ttsPlaying ? 'Озвучиваем...' : 'Нажмите ▶, чтобы продолжить')
                          : preview,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: palette.text,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Настройки озвучки',
                icon: Icon(Icons.tune, size: 20, color: palette.text),
                onPressed: _openTtsSheet,
              ),
              IconButton(
                tooltip: 'Остановить',
                icon: Icon(
                  Icons.stop_circle_outlined,
                  size: 22,
                  color: palette.text,
                ),
                onPressed: _stopTts,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openTtsVoicePicker() async {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    if (_ttsVoices.isEmpty && !_ttsVoicesLoading) {
      setState(() => _ttsVoicesLoading = true);
      final voices = await _ttsService.getVoices();
      if (!mounted) return;
      setState(() {
        _ttsVoices = voices;
        _ttsVoicesLoading = false;
      });
    }
    if (!mounted) return;
    final searchCtrl = TextEditingController();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final q = searchCtrl.text.trim().toLowerCase();
            final filtered = q.isEmpty
                ? _ttsVoices
                : _ttsVoices
                    .where((v) =>
                        v.displayName.toLowerCase().contains(q))
                    .toList();
            final defaultLocale =
                _ttsVoiceLocale.isNotEmpty ? _ttsVoiceLocale : _defaultTtsLocale();
            return SizedBox(
              height: MediaQuery.of(ctx).size.height * 0.72,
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
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: TextField(
                      controller: searchCtrl,
                      onChanged: (_) => setModalState(() {}),
                      style: TextStyle(color: palette.text),
                      decoration: InputDecoration(
                        hintText: 'Поиск голоса или языка (например, ru)',
                        hintStyle: TextStyle(color: palette.secondaryText),
                        prefixIcon: Icon(Icons.search, color: palette.accent),
                        isDense: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
                  if (_ttsVoicesLoading)
                    LinearProgressIndicator(color: palette.accent),
                  Expanded(
                    child: ListView(
                      children: [
                        ListTile(
                          dense: true,
                          leading: Icon(Icons.auto_awesome,
                              color: palette.accent, size: 20),
                          title: Text(
                            'Автоматически ($defaultLocale)',
                            style: TextStyle(color: palette.text),
                          ),
                          subtitle: Text(
                            'Системный голос для языка книги',
                            style: TextStyle(
                              color: palette.secondaryText,
                              fontSize: 11.5,
                            ),
                          ),
                          trailing: _ttsVoiceName.isEmpty
                              ? Icon(Icons.check, color: palette.accent)
                              : null,
                          onTap: () async {
                            Navigator.of(ctx).pop();
                            setState(() {
                              _ttsVoiceName = '';
                              _ttsVoiceLocale = '';
                            });
                            await _saveTtsPrefs();
                            await _applyTtsSettings();
                          },
                        ),
                        if (!_ttsVoicesLoading && filtered.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(
                              _ttsVoices.isEmpty
                                  ? 'Системные голоса не найдены. Проверьте, что в настройках Android установлен движок синтеза речи (Настройки → Специальные возможности → Синтез речи).'
                                  : 'Ничего не найдено',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: palette.secondaryText,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ...filtered.map((v) {
                          final selected = v.name == _ttsVoiceName &&
                              v.locale == _ttsVoiceLocale;
                          return ListTile(
                            dense: true,
                            title: Text(
                              v.name,
                              style: TextStyle(
                                color: selected
                                    ? palette.accent
                                    : palette.text,
                                fontWeight: selected
                                    ? FontWeight.w700
                                    : FontWeight.normal,
                                fontSize: 13.5,
                              ),
                            ),
                            subtitle: Text(
                              v.locale,
                              style: TextStyle(
                                color: palette.secondaryText,
                                fontSize: 11.5,
                              ),
                            ),
                            trailing: selected
                                ? Icon(Icons.check, color: palette.accent)
                                : null,
                            onTap: () async {
                              Navigator.of(ctx).pop();
                              setState(() {
                                _ttsVoiceName = v.name;
                                _ttsVoiceLocale = v.locale;
                              });
                              await _saveTtsPrefs();
                              await _applyTtsSettings();
                              _showReaderSnack('Голос: ${v.displayName}');
                            },
                          );
                        }),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
    searchCtrl.dispose();
  }

  Future<void> _openTtsSheet() async {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final effectiveLocale = _ttsVoiceLocale.isNotEmpty
                ? _ttsVoiceLocale
                : _defaultTtsLocale();
            final voiceLabel = _ttsVoiceName.isEmpty
                ? 'Автоматически ($effectiveLocale)'
                : '${_ttsVoiceLocale.isNotEmpty ? '$_ttsVoiceLocale • ' : ''}$_ttsVoiceName';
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
                          color: palette.secondaryText.withOpacity(0.4),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Icon(Icons.record_voice_over,
                            color: palette.accent, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Озвучка книги',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: palette.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Читает текст текущей главы по предложениям: подсвечивает озвучиваемое, при включённом следовании прокручивает/перелистывает за голосом.',
                      style: TextStyle(
                        fontSize: 12,
                        color: palette.secondaryText,
                      ),
                    ),
                    const SizedBox(height: 10),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(Icons.voice_over_off_outlined,
                          color: palette.accent, size: 20),
                      title: Text(
                        'Голос',
                        style: TextStyle(color: palette.text, fontSize: 14),
                      ),
                      subtitle: Text(
                        voiceLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: palette.secondaryText,
                          fontSize: 12,
                        ),
                      ),
                      trailing: Icon(Icons.chevron_right,
                          color: palette.secondaryText),
                      onTap: () async {
                        await _openTtsVoicePicker();
                        setModalState(() {});
                      },
                    ),
                    Row(
                      children: [
                        Text(
                          'Скорость чтения',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: palette.secondaryText,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${_ttsSpeed.toStringAsFixed(1)}x',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                            color: palette.accent,
                          ),
                        ),
                      ],
                    ),
                    Slider(
                      min: 0.5,
                      max: 2.0,
                      divisions: 15,
                      activeColor: palette.accent,
                      value: _ttsSpeed.clamp(0.5, 2.0).toDouble(),
                      onChanged: (v) {
                        setState(() => _ttsSpeed = v);
                        setModalState(() {});
                        _applyTtsSettings();
                      },
                      onChangeEnd: (_) => _saveTtsPrefs(),
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: palette.accent,
                      title: Text(
                        'Следовать за озвучкой (прокрутка/страницы)',
                        style: TextStyle(fontSize: 13, color: palette.text),
                      ),
                      value: _ttsFollow,
                      onChanged: (v) {
                        setState(() => _ttsFollow = v);
                        setModalState(() {});
                        _saveTtsPrefs();
                      },
                    ),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: palette.accent,
                      title: Text(
                        'Авто-переход к следующей главе',
                        style: TextStyle(fontSize: 13, color: palette.text),
                      ),
                      value: _ttsAutoNext,
                      onChanged: (v) {
                        setState(() => _ttsAutoNext = v);
                        setModalState(() {});
                        _saveTtsPrefs();
                      },
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: _ttsPlaying
                                ? null
                                : () {
                                    Navigator.of(ctx).pop();
                                    if (_ttsCurrentUnit != null) {
                                      _resumeTts();
                                    } else {
                                      _startTtsFromCurrent();
                                    }
                                  },
                            icon: const Icon(Icons.play_arrow, size: 18),
                            label: Text(
                              _ttsPlaying
                                  ? 'Идёт озвучка'
                                  : (_ttsCurrentUnit != null
                                      ? 'Продолжить'
                                      : 'Начать озвучку'),
                            ),
                          ),
                        ),
                        if (_ttsPlaying || _ttsCurrentUnit != null) ...[
                          const SizedBox(width: 8),
                          OutlinedButton.icon(
                            onPressed: () {
                              Navigator.of(ctx).pop();
                              _stopTts();
                            },
                            icon: Icon(
                              Icons.stop_circle_outlined,
                              size: 18,
                              color: palette.text,
                            ),
                            label: Text(
                              'Стоп',
                              style: TextStyle(color: palette.text),
                            ),
                          ),
                        ],
                      ],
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

  void _updateAppearance(ReaderAppearance next) {
    final prevMode = _appearance.pageMode;
    final modeChanged = next.pageMode != prevMode;
    final volumeChanged =
        next.volumeButtonsTurnPages != _appearance.volumeButtonsTurnPages;
    final displayChanged = next.textDisplay != _appearance.textDisplay;
    if (modeChanged && prevMode == ReaderPageMode.scroll) {
      // Запоминаем точный абзац, который читатель видит вверху экрана.
      _captureScrollAnchor();
    }
    final anchorChapter = _currentChapterIndex;
    final anchorOrder = _anchorParagraphOrder;
    final anchorFraction = _anchorParagraphFraction;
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
    if (modeChanged) {
      // Перезагружаем главу в новом режиме с привязкой к тому же абзацу —
      // перескока назад/вперёд при смене «прокрутка ↔ листание» нет.
      _loadChapter(
        anchorChapter,
        anchorOrder: anchorOrder >= 0 ? anchorOrder : null,
        anchorFraction: anchorOrder >= 0 ? anchorFraction : null,
      );
    }
  }

  Future<void> _setEngineMode(TranslationEngineMode mode) async {
    if (_settings.engineMode == mode) return;
    final updated = _settings.copyWith(engineMode: mode);
    await widget.settingsService.saveSettings(updated);
    widget.translatorService.settings = updated;
    widget.queueController.updateSettings(updated);
    widget.onSettingsChanged(updated);
    if (mounted) {
      setState(() => _settings = updated);
    }
    if (mode == TranslationEngineMode.offlineNeural && mounted) {
      bool installed = false;
      for (final model in NeuralTranslatorService.models) {
        if (await NeuralTranslatorService.instance.isInstalled(model.id)) {
          installed = true;
          break;
        }
      }
      if (!installed && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Оф.ИИ: модель ещё не скачана. Настройки → Офлайн-нейроперевод (OPUS-MT).',
            ),
          ),
        );
      }
    }
  }

  Future<void> _openEnginePickerSheet() async {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final mode = _settings.engineMode;

        Widget tile({
          required TranslationEngineMode value,
          required IconData icon,
          required String title,
          required String subtitle,
        }) {
          final selected = mode == value;
          return ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
            leading: Icon(
              icon,
              color: selected ? palette.accent : palette.text,
              size: 22,
            ),
            title: Text(
              title,
              style: TextStyle(
                color: palette.text,
                fontSize: 15,
                fontWeight: selected ? FontWeight.bold : FontWeight.w500,
              ),
            ),
            subtitle: Text(
              subtitle,
              style: TextStyle(color: palette.secondaryText, fontSize: 12),
            ),
            trailing: selected
                ? Icon(Icons.check_circle, color: palette.accent, size: 20)
                : null,
            onTap: () {
              Navigator.of(ctx).pop();
              _setEngineMode(value);
            },
          );
        }

        return Container(
          decoration: BoxDecoration(
            color: palette.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          ),
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
          child: SafeArea(
            top: false,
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
                  'Движок перевода',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                    color: palette.text,
                  ),
                ),
                const SizedBox(height: 6),
                tile(
                  value: TranslationEngineMode.groqCloud,
                  icon: Icons.bolt,
                  title: 'ИИ',
                  subtitle: 'Облачные ИИ-модели — нужен интернет и API-ключ',
                ),
                tile(
                  value: TranslationEngineMode.offlineLocal,
                  icon: Icons.offline_pin_outlined,
                  title: 'Офл',
                  subtitle: 'Офлайн-словарь Google ML Kit — быстро, без интернета',
                ),
                tile(
                  value: TranslationEngineMode.offlineNeural,
                  icon: Icons.psychology_outlined,
                  title: 'Оф.ИИ',
                  subtitle:
                      'Локальная нейросеть OPUS-MT (EN↔RU) — без интернета, медленнее',
                ),
                const SizedBox(height: 4),
                Text(
                  'Модель для Оф.ИИ скачивается в Настройках → Офлайн-нейроперевод (OPUS-MT).',
                  style: TextStyle(color: palette.secondaryText, fontSize: 11),
                ),
              ],
            ),
          ),
        );
      },
    );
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
    int? startPage,
    double? startScrollOffset,
    int? anchorOrder,
    double? anchorFraction,
    bool saveProgress = true,
  }) async {
    if (_chapters.isEmpty) return;
    final safeIdx = index.clamp(0, _chapters.length - 1);
    final isScroll = _appearance.pageMode == ReaderPageMode.scroll;
    final targetOrder = anchorOrder ?? -1;
    final targetFraction = anchorOrder != null
        ? (anchorFraction ?? 0.0).clamp(0.0, 1.0).toDouble()
        : 0.0;
    if (isScroll) _isRestoringScrollPosition = true;
    setState(() {
      _currentChapterIndex = safeIdx;
      _currentPageInChapter = startPage ?? 0;
      _currentScrollOffset = startScrollOffset ?? 0.0;
      _anchorParagraphOrder = targetOrder;
      _anchorParagraphFraction = targetFraction;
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
      _paragraphsChapterIndex = safeIdx;
      _loadingChapter = false;
    });

    if (isScroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!_scrollController.hasClients) {
          _isRestoringScrollPosition = false;
          return;
        }
        if (anchorOrder != null) {
          _jumpToScrollParagraph(safeIdx, targetOrder, targetFraction);
        } else if (startScrollOffset != null) {
          final maxScroll = _scrollController.position.maxScrollExtent;
          final targetOffset = startScrollOffset >= 900000.0
              ? maxScroll
              : startScrollOffset.clamp(0.0, maxScroll);
          _scrollController.jumpTo(targetOffset);
          _currentScrollOffset = targetOffset;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _isRestoringScrollPosition = false;
            _captureScrollAnchor();
          });
        } else {
          _scrollController.jumpTo(0);
          _currentScrollOffset = 0.0;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _isRestoringScrollPosition = false;
            _captureScrollAnchor();
          });
        }
      });
    }

    if (saveProgress) {
      await _persistReadingProgressNow(captureAnchor: !isScroll);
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
      _paragraphsChapterIndex = _currentChapterIndex;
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
                        Tab(text: 'Заметки (${_bookmarks.length})'),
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
                                  child: Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Text(
                                      'Пока нет заметок и выделений.\nВыделите текст при чтении и нажмите «Выделить» или «Заметка»',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: palette.secondaryText,
                                      ),
                                    ),
                                  ),
                                )
                              : ListView.builder(
                                  itemCount: _bookmarks.length,
                                  itemBuilder: (context, index) {
                                    final b = _bookmarks[index];
                                    final note = b.noteText.trim();
                                    final isPlainBookmark = b.quoteText.length <= 4;
                                    return ListTile(
                                      leading: Icon(
                                        isPlainBookmark
                                            ? Icons.bookmark
                                            : Icons.format_quote,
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
                                      subtitle: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (note.isNotEmpty)
                                            Padding(
                                              padding: const EdgeInsets.only(
                                                top: 4,
                                              ),
                                              child: Text(
                                                note,
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.w600,
                                                  color: palette.accent,
                                                ),
                                              ),
                                            ),
                                          const SizedBox(height: 2),
                                          Text(
                                            b.chapterTitle,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: palette.secondaryText,
                                            ),
                                          ),
                                        ],
                                      ),
                                      trailing: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            tooltip: 'Изменить заметку',
                                            icon: Icon(
                                              Icons.edit_outlined,
                                              size: 18,
                                              color: palette.accent,
                                            ),
                                            onPressed: () {
                                              Navigator.of(ctx).pop();
                                              _openNoteEditor(existing: b);
                                            },
                                          ),
                                          IconButton(
                                            tooltip: 'Удалить',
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
                                        ],
                                      ),
                                      onTap: () {
                                        Navigator.of(ctx).pop();
                                        _jumpToBookmark(b);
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
                                    _loadChapter(
                                      h.chapterIndex,
                                      anchorOrder: h.orderIndex,
                                      anchorFraction: 0.0,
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
            final engineMode = _settings.engineMode;
            final isAiEngine = engineMode != TranslationEngineMode.offlineLocal &&
                engineMode != TranslationEngineMode.offlineNeural;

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
                          selected: isAiEngine,
                          onTap: () async {
                            await _setEngineMode(
                              TranslationEngineMode.groqCloud,
                            );
                            setModalState(() {});
                          },
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.offline_pin_outlined,
                          label: 'Офлайн',
                          selected: engineMode ==
                              TranslationEngineMode.offlineLocal,
                          onTap: () async {
                            await _setEngineMode(
                              TranslationEngineMode.offlineLocal,
                            );
                            setModalState(() {});
                          },
                        ),
                        const SizedBox(width: 8),
                        _modeChip(
                          palette: palette,
                          icon: Icons.psychology_outlined,
                          label: 'Оф.ИИ',
                          selected: engineMode ==
                              TranslationEngineMode.offlineNeural,
                          onTap: () async {
                            await _setEngineMode(
                              TranslationEngineMode.offlineNeural,
                            );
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
    _scrollTapHandled = true;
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
    // TTS-подсветка берётся из состояния читалки.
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

    final savedRanges = HighlightMatcher.findRanges(
      text: formatted,
      bookmarks: _bookmarks
          .where((b) => b.chapterIndex == chapterIndex)
          .toList(),
      paragraphOrder: paragraph.orderIndex,
      opacity: palette.brightness == Brightness.dark ? 0.32 : 0.48,
    );
    final ttsRange = _ttsRangeFor(
      chapterIndex: chapterIndex,
      paragraphOrder: paragraph.orderIndex,
      isOriginalText: isOriginalText,
      formatted: formatted,
      color: palette.accent.withOpacity(0.35),
    );

    final tokens = _tokenize(formatted);
    final spans = <InlineSpan>[];
    int charPos = 0;

    for (int i = 0; i < tokens.length; i++) {
      final token = tokens[i];
      final tokenStart = charPos;
      final tokenEnd = charPos + token.length;
      charPos = tokenEnd;
      final norm = _normalizeWord(token);
      final isWord = norm.isNotEmpty;
      final isHighlighted = isWord && activeToken != null && i == activeToken;
      final ttsColor = ttsRange != null &&
              tokenStart < ttsRange.end &&
              tokenEnd > ttsRange.start
          ? ttsRange.color
          : null;
      final savedColor = ttsColor ??
          (savedRanges.isEmpty
              ? null
              : HighlightMatcher.colorAt(savedRanges, tokenStart, tokenEnd));

      if (!isWord) {
        spans.add(
          TextSpan(
            text: token,
            style: savedColor != null
                ? baseStyle.copyWith(backgroundColor: savedColor)
                : null,
          ),
        );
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
                : savedColor != null
                    ? baseStyle.copyWith(backgroundColor: savedColor)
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
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _isReadingSessionActive = true;
      _lastReadingTick = DateTime.now();
      if (!_showControls) _applySystemBars(visible: false);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      if (state != AppLifecycleState.inactive) {
        _onReadingTick(flushNow: true);
        _isReadingSessionActive = false;
      }
      _saveProgressDebounce?.cancel();
      _persistReadingProgressNow();
      BookDatabase.instance.createAutoBackup(force: true);
    }
  }

  void _onReadingTick({bool flushNow = false}) {
    final now = DateTime.now();
    if (_isReadingSessionActive) {
      var elapsed = now.difference(_lastReadingTick).inSeconds;
      if (elapsed < 0) elapsed = 0;
      if (elapsed > 30) elapsed = 30;
      _pendingReadingSeconds += elapsed;
    }
    _lastReadingTick = now;
    if (flushNow || _pendingReadingSeconds >= 30 || _pendingReadingPages >= 5) {
      _flushReadingActivity();
    }
  }

  void _flushReadingActivity() {
    final seconds = _pendingReadingSeconds;
    final pages = _pendingReadingPages;
    if (seconds <= 0 && pages <= 0) return;
    _pendingReadingSeconds = 0;
    _pendingReadingPages = 0;
    BookDatabase.instance.addReadingActivity(
      bookId: widget.book.id,
      seconds: seconds,
      pages: pages,
    );
  }

  void _countReadingPageTurn(int page) {
    final chapter = _currentChapterIndex;
    if (_lastCountedChapter != chapter) {
      _lastCountedChapter = chapter;
      _lastCountedPage = page;
      return;
    }
    if (_lastCountedPage != page) {
      _lastCountedPage = page;
      _pendingReadingPages++;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ttsSession++;
    _ttsService.dispose();
    _readingTimer?.cancel();
    _onReadingTick(flushNow: true);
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
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ReaderPalette.of(_appearance.colorTheme);
    final currentChapterTitle = _chapters.isNotEmpty
        ? _chapters[_currentChapterIndex].title
        : 'Глава 1';
    final engineMode = _settings.engineMode;
    final engineIcon = engineMode == TranslationEngineMode.offlineNeural
        ? Icons.psychology
        : engineMode == TranslationEngineMode.offlineLocal
            ? Icons.offline_pin
            : Icons.bolt;
    final engineLabel = engineMode == TranslationEngineMode.offlineNeural
        ? 'Оф.ИИ'
        : engineMode == TranslationEngineMode.offlineLocal
            ? 'Офл'
            : 'ИИ';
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
          appBar: !_showControls
              ? null
              : AppBar(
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
                    engineIcon,
                    size: 14,
                    color: palette.accent,
                  ),
                  label: Text(
                    engineLabel,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: palette.text,
                    ),
                  ),
                  backgroundColor: palette.background,
                  side: BorderSide(color: palette.accent.withOpacity(0.45)),
                  onPressed: _openEnginePickerSheet,
                ),
              ),
              IconButton(
                icon: Icon(
                  Icons.record_voice_over,
                  color: _ttsPlaying ? palette.accent : palette.text,
                  size: 21,
                ),
                tooltip: _ttsPlaying ? 'Пауза озвучки' : 'Озвучка книги (TTS)',
                onPressed: () {
                  if (_ttsPlaying) {
                    _pauseTts();
                  } else {
                    _openTtsSheet();
                  }
                },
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
              Padding(
                padding: _showControls
                    ? EdgeInsets.zero
                    : EdgeInsets.only(
                        top: MediaQuery.viewPaddingOf(context).top,
                        bottom: MediaQuery.viewPaddingOf(context).bottom,
                      ),
                child: Column(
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
                                initialAnchorParagraphOrder:
                                    _anchorParagraphOrder >= 0
                                        ? _anchorParagraphOrder
                                        : null,
                                initialAnchorParagraphFraction:
                                    _anchorParagraphFraction,
                                bookProgressPercent: _overallProgress,
                                onPageChanged: (page) {
                                  _currentPageInChapter = page;
                                  _countReadingPageTurn(page);
                                  _scheduleSaveReadingProgress();
                                },
                                onAnchorParagraphChanged: (order) {
                                  _anchorParagraphOrder = order;
                                  _anchorParagraphFraction = 0.0;
                                },
                                ttsParagraphOrder:
                                    _ttsActiveChapter == _currentChapterIndex
                                        ? _ttsActiveOrder
                                        : null,
                                ttsIsOriginal: _ttsActiveIsOriginal,
                                ttsStart:
                                    _ttsActiveChapter == _currentChapterIndex
                                        ? _ttsActiveStart
                                        : null,
                                ttsEnd: _ttsActiveChapter == _currentChapterIndex
                                    ? _ttsActiveEnd
                                    : null,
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
                                onNoteSelection: (quote, page) =>
                                    _openNoteEditor(
                                  quote: quote,
                                  pageIndex: page,
                                ),
                                onBrightnessDelta: _handleBrightnessDelta,
                                onLookupWordInContext: _lookupWordInContext,
                              ),
                  ),
                ],
                ),
              ),
              if (_showControls &&
                  _appearance.pageMode == ReaderPageMode.scroll &&
                  !_loadingChapter)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _openTocAndBookmarksSheet,
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(14, 5, 14, 7),
                      color: palette.background.withOpacity(0.92),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(2),
                            child: LinearProgressIndicator(
                              value: _overallProgress,
                              minHeight: 3,
                              backgroundColor:
                                  palette.secondaryText.withOpacity(0.2),
                              color: palette.accent,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '${_currentChapterIndex + 1}. $currentChapterTitle',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: palette.secondaryText,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                '${(_overallProgress * 100).round()}%',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: palette.accent,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (_autoScrollEnabled && _showControls)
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
              if ((_ttsPlaying || _ttsCurrentUnit != null) && _showControls)
                _buildTtsBar(palette),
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
    final screenSize = MediaQuery.of(context).size;

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        _scrollTapDownTime = DateTime.now();
        _scrollTapDownPos = event.position;
        _scrollTapHandled = false;
      },
      onPointerUp: (event) {
        final downTime = _scrollTapDownTime;
        final downPos = _scrollTapDownPos;
        _scrollTapDownTime = null;
        _scrollTapDownPos = null;
        if (downTime == null || downPos == null) return;
        final elapsed = DateTime.now().difference(downTime).inMilliseconds;
        final distance = (event.position - downPos).distance;
        if (elapsed > 240 || distance > 14.0) return;
        final localPos = event.localPosition;
        Future.delayed(const Duration(milliseconds: 30), () {
          if (!mounted || _scrollTapHandled) return;
          _handleScrollTapUp(localPos, screenSize);
        });
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onVerticalDragUpdate: (details) {
          final w = screenSize.width;
          final h = screenSize.height;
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
                  label: 'Выделить',
                  onPressed: () {
                    selectableRegionState.hideToolbar();
                    _saveHighlightedQuote(cleanText, 0xFFFFD54F, 0);
                  },
                ),
                ContextMenuButtonItem(
                  label: 'Заметка',
                  onPressed: () {
                    selectableRegionState.hideToolbar();
                    _openNoteEditor(quote: cleanText);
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
            key: _scrollViewportKey,
            controller: _scrollController,
            padding: EdgeInsets.fromLTRB(
              _appearance.horizontalMargin,
              18,
              _appearance.horizontalMargin,
              _showControls ? 72 : 32,
            ),
            itemCount: _scrollEntries.length,
            itemBuilder: (context, index) {
              final entry = _scrollEntries[index];
              Widget child;

              if (entry.isChapterHeader) {
                child = Padding(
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
              } else {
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

                child = Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_appearance.isOriginalOnly)
                        _scrollPlainText(
                          rawText: p.sourceText,
                          palette: palette,
                          chapterIndex: entry.chapterIndex,
                          paragraphOrder: p.orderIndex,
                          style: translatedStyle,
                          isOriginalText: true,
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
                        _scrollPlainText(
                          rawText: p.translatedText!,
                          palette: palette,
                          chapterIndex: entry.chapterIndex,
                          paragraphOrder: p.orderIndex,
                          style: translatedStyle,
                          isOriginalText: false,
                        )
                      else
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: _scrollPlainText(
                                rawText: p.sourceText,
                                palette: palette,
                                chapterIndex: entry.chapterIndex,
                                paragraphOrder: p.orderIndex,
                                style: TextStyle(
                                  fontFamily: fontFam,
                                  fontSize: _appearance.fontSize - 1,
                                  height: _appearance.lineHeight,
                                  color: palette.secondaryText,
                                ),
                                isOriginalText: true,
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
              }

              return KeyedSubtree(
                key: _scrollEntryKeyFor(entry),
                child: child,
              );
            },
          ),
        ),
      ),
    );
  }
}
