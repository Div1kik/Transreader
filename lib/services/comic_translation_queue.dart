import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../db/book_database.dart';
import '../models/comic_models.dart';
import 'comic_translation_service.dart';
import 'settings_service.dart';
import 'translator_service.dart';

/// Снимок состояния очереди для UI (оверлей в читалке, баннер в библиотеке).
class ComicQueueState {
  final bool isRunning;
  final String activeBookId;
  final int activePageIndex;

  /// Номер страницы для отображения (с 1).
  final int activePageNumber;

  /// Всего страниц в книге (для «стр. N из M»).
  final int totalPages;
  final String label;
  final String stage;
  final int sessionDone;
  final int sessionTotal;
  final int rateLimitWaitSeconds;
  final bool waitingNetwork;
  final String errorMessage;
  final bool hasPendingJobs;

  const ComicQueueState({
    this.isRunning = false,
    this.activeBookId = '',
    this.activePageIndex = -1,
    this.activePageNumber = 0,
    this.totalPages = 0,
    this.label = '',
    this.stage = '',
    this.sessionDone = 0,
    this.sessionTotal = 0,
    this.rateLimitWaitSeconds = 0,
    this.waitingNetwork = false,
    this.errorMessage = '',
    this.hasPendingJobs = false,
  });

  static const Object _keep = Object();

  ComicQueueState copyWith({
    bool? isRunning,
    Object? activeBookId = _keep,
    int? activePageIndex,
    int? activePageNumber,
    int? totalPages,
    String? label,
    String? stage,
    int? sessionDone,
    int? sessionTotal,
    int? rateLimitWaitSeconds,
    bool? waitingNetwork,
    String? errorMessage,
    bool? hasPendingJobs,
  }) {
    return ComicQueueState(
      isRunning: isRunning ?? this.isRunning,
      activeBookId: identical(activeBookId, _keep)
          ? this.activeBookId
          : activeBookId as String,
      activePageIndex: activePageIndex ?? this.activePageIndex,
      activePageNumber: activePageNumber ?? this.activePageNumber,
      totalPages: totalPages ?? this.totalPages,
      label: label ?? this.label,
      stage: stage ?? this.stage,
      sessionDone: sessionDone ?? this.sessionDone,
      sessionTotal: sessionTotal ?? this.sessionTotal,
      rateLimitWaitSeconds:
          rateLimitWaitSeconds ?? this.rateLimitWaitSeconds,
      waitingNetwork: waitingNetwork ?? this.waitingNetwork,
      errorMessage: errorMessage ?? this.errorMessage,
      hasPendingJobs: hasPendingJobs ?? this.hasPendingJobs,
    );
  }
}

/// Фоновая очередь перевода страниц комиксов.
///
/// Задания хранятся в таблице `comic_translation_queue`, поэтому перевод
/// продолжается после закрытия читалки (пока жив процесс приложения) и
/// возобновляется после перезапуска приложения с того же места.
class ComicTranslationQueue extends ChangeNotifier {
  ComicTranslationQueue._();
  static final ComicTranslationQueue instance = ComicTranslationQueue._();

  static const String _prefPaused = 'comic_queue_paused';
  static const int _maxAttempts = 3;
  static const int _maxConsecutiveFailures = 3;

  final BookDatabase _db = BookDatabase.instance;

  ComicQueueState _state = const ComicQueueState();
  ComicQueueState get state => _state;

  bool _running = false;
  bool _initialized = false;
  bool _stopRequested = false;
  bool _offlineMode = false;
  String? _activeBookId;
  int? _activeJobId;
  int _activePageIndex = -1;

  /// Слушатели, которым нужны уведомления о завершении конкретной страницы
  /// (читалка перечитывает изменившиеся страницы из БД).
  final List<void Function(String bookId, int pageId)> _pageListeners = [];
  void addPageListener(void Function(String bookId, int pageId) listener) {
    _pageListeners.add(listener);
  }

  void removePageListener(void Function(String bookId, int pageId) listener) {
    _pageListeners.remove(listener);
  }

  void _emitPage(String bookId, int pageId) {
    for (final listener in List.of(_pageListeners)) {
      try {
        listener(bookId, pageId);
      } catch (_) {}
    }
  }

  void _setState(ComicQueueState next) {
    _state = next;
    notifyListeners();
  }

  bool get isRunning => _running;

  bool isTranslatingPage(String bookId, int pageIndex) =>
      _running && _activeBookId == bookId && _activePageIndex == pageIndex;

  /// Вызывается один раз при запуске приложения.
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      await _db.resetRunningComicJobs();
      final remaining = await _db.getComicQueueJobs();
      final pending = remaining.where((j) => j.isPending).length;
      final prefs = await SharedPreferences.getInstance();
      final paused = prefs.getBool(_prefPaused) ?? false;
      _setState(
        _state.copyWith(hasPendingJobs: pending > 0, sessionDone: 0, sessionTotal: pending),
      );
      if (pending > 0 && !paused) {
        // Не блокируем запуск приложения.
        Future.microtask(() => start());
      }
    } catch (_) {}
  }

  Future<String> _ocrScriptLabel() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString('comic_ocr_script') ??
          'Латиница (EN, RU, EU)';
    } catch (_) {
      return 'Латиница (EN, RU, EU)';
    }
  }

  /// Ставит страницы в очередь. Возвращает число реально добавленных
  /// (уже переведённые и уже стоящие в очереди пропускаются).
  Future<int> enqueue({
    required String bookId,
    required List<int> pageIndices,
    required String targetLanguage,
    String? ocrScriptLabel,
    String label = '',
  }) async {
    final script = ocrScriptLabel ?? await _ocrScriptLabel();
    final added = await _db.enqueueComicTranslation(
      bookId: bookId,
      pageIndices: pageIndices,
      targetLanguage: targetLanguage,
      ocrScript: script,
      label: label,
    );
    if (added > 0) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_prefPaused, false);
      } catch (_) {}
      await _refreshHasPending();
    }
    return added;
  }

  Future<void> _refreshHasPending() async {
    try {
      final jobs = await _db.getComicQueueJobs();
      final hasPending = jobs.any((j) => j.isPending || j.isRunning);
      if (hasPending != _state.hasPendingJobs) {
        _setState(_state.copyWith(hasPendingJobs: hasPending));
      }
    } catch (_) {}
  }

  Future<int> pendingCount(String bookId) async {
    final jobs = await _db.getComicQueueJobs(bookId: bookId);
    return jobs.where((j) => j.isPending || j.isRunning).length;
  }

  Future<int> errorCount(String bookId) async {
    final jobs = await _db.getComicQueueJobs(bookId: bookId);
    return jobs.where((j) => j.isError).length;
  }

  Future<void> resume() => start();

  /// Запускает обработку очереди (если ещё не запущена).
  Future<void> start() async {
    if (_running) return;
    _running = true;
    _stopRequested = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefPaused, false);
    } catch (_) {}

    TranslatorSettings settings;
    try {
      settings = await SettingsService().loadSettings();
    } catch (_) {
      settings = const TranslatorSettings();
    }
    final translator = TranslatorService(settings: settings);
    _offlineMode = settings.engineMode == TranslationEngineMode.offlineLocal ||
        settings.engineMode == TranslationEngineMode.offlineNeural;

    final initialJobs = await _db.getComicQueueJobs();
    final initialPending = initialJobs.where((j) => j.isPending).length;
    int sessionDone = 0;
    int sessionTotal = initialPending;

    _setState(
      _state.copyWith(
        isRunning: true,
        sessionDone: 0,
        sessionTotal: sessionTotal,
        rateLimitWaitSeconds: 0,
        waitingNetwork: false,
        errorMessage: '',
        hasPendingJobs: initialPending > 0,
      ),
    );

    int consecutiveFailures = 0;
    String? fatalError;

    try {
      while (!_stopRequested) {
        final job = await _db.getNextComicQueueJob();
        if (job == null || job.id == null) break;

        final page = await _db.getComicPageById(job.pageId);
        if (page == null) {
          await _db.deleteComicQueueJob(job.id!);
          continue;
        }
        if (page.isTranslated) {
          await _db.deleteComicQueueJob(job.id!);
          sessionDone++;
          _setState(_state.copyWith(sessionDone: sessionDone));
          continue;
        }

        if (!_offlineMode) {
          final online = await _waitForInternet();
          if (!online || _stopRequested) break;
        }

        _activeBookId = job.bookId;
        _activeJobId = job.id;
        _activePageIndex = job.pageIndex;

        await _db.updateComicQueueJob(job.id!, status: 'running', error: '');
        final totalPages = await _countPages(job.bookId);
        _setState(
          _state.copyWith(
            isRunning: true,
            activeBookId: job.bookId,
            activePageIndex: job.pageIndex,
            activePageNumber: job.pageIndex + 1,
            totalPages: totalPages,
            label: job.label,
            stage: 'Распознаём текст...',
            sessionDone: sessionDone,
            sessionTotal: sessionTotal < sessionDone + 1
                ? sessionDone + 1
                : sessionTotal,
            errorMessage: '',
            rateLimitWaitSeconds: 0,
            waitingNetwork: false,
          ),
        );

        try {
          final script =
              ComicPageTranslator.scriptLabels[job.ocrScript] ??
                  TextRecognitionScript.latin;
          final regions = await ComicPageTranslator.instance.processPage(
            page: page,
            translator: translator,
            targetLanguage: job.targetLanguage,
            script: script,
            onStatus: (status) {
              if (_activeJobId != job.id) return;
              _setState(_state.copyWith(stage: status));
            },
          );
          final json = ComicTextRegion.encodeList(regions);
          await _db.updateComicPageRegions(
            pageId: job.pageId,
            regionsJson: json,
          );
          await _db.refreshComicChapterStatus(job.bookId, job.chapterIndex);
          await _db.deleteComicQueueJob(job.id!);
          sessionDone++;
          consecutiveFailures = 0;
          _emitPage(job.bookId, job.pageId);
          _setState(
            _state.copyWith(
              stage: 'Готово',
              sessionDone: sessionDone,
            ),
          );
          if (!_stopRequested && !_offlineMode) {
            await Future<void>.delayed(const Duration(milliseconds: 500));
          }
        } on ModelRateLimitException catch (rateErr) {
          final attempts = job.attempts + 1;
          if (attempts >= _maxAttempts) {
            await _db.updateComicQueueJob(
              job.id!,
              status: 'error',
              attempts: attempts,
              error: 'Лимит запросов: ${rateErr.rawMessage}',
            );
            consecutiveFailures++;
          } else {
            await _db.updateComicQueueJob(
              job.id!,
              status: 'pending',
              attempts: attempts,
            );
            final waitSec = rateErr.retryAfterSeconds.clamp(3, 90);
            final completedWait = await _waitWithCountdown(waitSec);
            if (!completedWait) {
              // Пользователь остановил очередь во время паузы.
              break;
            }
          }
        } catch (e) {
          consecutiveFailures++;
          final attempts = job.attempts + 1;
          final message = e.toString().replaceFirst('Exception: ', '');
          if (attempts >= _maxAttempts) {
            await _db.updateComicQueueJob(
              job.id!,
              status: 'error',
              attempts: attempts,
              error: message,
            );
          } else {
            await _db.updateComicQueueJob(
              job.id!,
              status: 'pending',
              attempts: attempts,
            );
          }
          _setState(_state.copyWith(errorMessage: message));
          if (consecutiveFailures >= _maxConsecutiveFailures) {
            fatalError = message;
            break;
          }
        } finally {
          _activeJobId = null;
          _activePageIndex = -1;
        }
      }
    } catch (e) {
      fatalError = e.toString().replaceFirst('Exception: ', '');
    }

    final remainingPending = await _countAllJobs(status: 'pending');
    _running = false;
    _stopRequested = false;
    _activeBookId = null;
    _activePageIndex = -1;
    _activeJobId = null;
    _setState(
      _state.copyWith(
        isRunning: false,
        activeBookId: '',
        activePageIndex: -1,
        activePageNumber: 0,
        stage: '',
        rateLimitWaitSeconds: 0,
        waitingNetwork: false,
        errorMessage: fatalError ?? _state.errorMessage,
        sessionDone: sessionDone,
        hasPendingJobs: remainingPending > 0,
      ),
    );
  }

  Future<int> _countAllJobs({required String status}) async {
    try {
      final jobs = await _db.getComicQueueJobs();
      return jobs.where((j) => j.status == status).length;
    } catch (_) {
      return 0;
    }
  }

  Future<int> _countPages(String bookId) async {
    try {
      final pages = await _db.getComicPages(bookId);
      return pages.length;
    } catch (_) {
      return 0;
    }
  }

  Future<bool> _hasInternet() async {
    try {
      final results = await Connectivity().checkConnectivity();
      return results.any((r) => r != ConnectivityResult.none);
    } catch (_) {
      return true;
    }
  }

  Future<bool> _waitForInternet() async {
    if (await _hasInternet()) return true;
    _setState(_state.copyWith(waitingNetwork: true, stage: 'Ждём сеть...'));
    while (!_stopRequested) {
      await Future<void>.delayed(const Duration(seconds: 3));
      if (await _hasInternet()) {
        _setState(_state.copyWith(waitingNetwork: false, stage: 'Распознаём текст...'));
        return true;
      }
    }
    _setState(_state.copyWith(waitingNetwork: false));
    return false;
  }

  Future<bool> _waitWithCountdown(int seconds) async {
    for (int left = seconds; left > 0; left--) {
      if (_stopRequested) return false;
      _setState(_state.copyWith(
        rateLimitWaitSeconds: left,
        stage: 'Лимит ИИ-модели, пауза $left с',
      ));
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (_stopRequested) return false;
    _setState(_state.copyWith(rateLimitWaitSeconds: 0));
    return true;
  }

  /// Останавливает очередь после текущей страницы. Оставшиеся задания
  /// сохраняются и будут продолжены позже (при следующем запуске приложения
  /// вручную или автоматически).
  Future<void> pause() async {
    _stopRequested = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefPaused, true);
    } catch (_) {}
  }

  /// Убирает из очереди все ожидающие/ошибочные страницы книги.
  /// Текущая обрабатываемая страница (если есть) будет доделана.
  Future<int> cancelBook(String bookId) async {
    final removed = await _db.clearComicQueue(bookId, includeErrors: true);
    await _refreshHasPending();
    return removed;
  }

  /// Повторно ставит ошибочные страницы книги в очередь и запускает её.
  Future<int> retryErrors(String bookId) async {
    final count = await _db.requeueErroredComicJobs(bookId);
    if (count > 0) {
      await _refreshHasPending();
      unawaited(start());
    }
    return count;
  }

  /// Сбрасывает зависшие задания (вызывается вручную из UI при необходимости).
  Future<void> resetStale() async {
    await _db.resetRunningComicJobs();
    await _refreshHasPending();
  }
}
