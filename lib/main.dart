import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'db/book_database.dart';
import 'models/book_models.dart';
import 'models/reader_theme_settings.dart';
import 'screens/collection_browse_screen.dart';
import 'screens/comic_reader_screen.dart';
import 'screens/pdf_reader_screen.dart';
import 'screens/reader_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/stats_screen.dart';
import 'services/book_parser.dart';
import 'services/comic_parser.dart';
import 'services/comic_translation_queue.dart';
import 'services/settings_service.dart';
import 'services/sync_service.dart';
import 'services/translation_queue.dart';
import 'services/translator_service.dart';
import 'widgets/shared_library_tab.dart';

class GlobalScreenOverlayController {
  static final GlobalScreenOverlayController instance =
      GlobalScreenOverlayController._();
  GlobalScreenOverlayController._();

  static const MethodChannel _systemChannel =
      MethodChannel('transreader/volume_keys');

  final ValueNotifier<double> screenBrightness = ValueNotifier<double>(0.75);
  final ValueNotifier<double> blueLightFilter = ValueNotifier<double>(0.0);

  Future<double> syncFromSystemBrightness() async {
    try {
      final sysVal =
          await _systemChannel.invokeMethod<double>('getWindowBrightness');
      if (sysVal != null) {
        final clamped = sysVal.clamp(0.0, 1.0);
        screenBrightness.value = clamped;
        return clamped;
      }
    } catch (_) {}
    return screenBrightness.value;
  }

  Future<void> setBrightness(double value) async {
    final clamped = value.clamp(0.0, 1.0);
    screenBrightness.value = clamped;
    try {
      await _systemChannel.invokeMethod<void>(
        'setWindowBrightness',
        {'value': clamped},
      );
    } catch (_) {}
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final initialAppearance = await ReaderAppearance.load();
  GlobalScreenOverlayController.instance.blueLightFilter.value =
      initialAppearance.blueLightFilter;
  await GlobalScreenOverlayController.instance.syncFromSystemBrightness();
  runApp(const TransReaderApp());
}

class TransReaderApp extends StatelessWidget {
  const TransReaderApp({super.key});

  @override
  Widget build(BuildContext context) {
    const warmAccent = Color(0xFFD98A3C);
    const warmBg = Color(0xFF191613);
    const warmCard = Color(0xFF241F1B);

    return MaterialApp(
      title: 'TransReader',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: warmBg,
        colorScheme: ColorScheme.fromSeed(
          seedColor: warmAccent,
          primary: warmAccent,
          secondary: const Color(0xFFE5A967),
          surface: warmCard,
          brightness: Brightness.dark,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF211C18),
          foregroundColor: Color(0xFFF3ECE4),
          elevation: 0,
        ),
        cardTheme: CardThemeData(
          color: warmCard,
          elevation: 2,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              color: const Color(0xFFE5A967).withOpacity(0.14),
            ),
          ),
        ),
        floatingActionButtonTheme: const FloatingActionButtonThemeData(
          backgroundColor: warmAccent,
          foregroundColor: Color(0xFF191613),
        ),
        useMaterial3: true,
      ),
      builder: (context, child) {
        return Stack(
          fit: StackFit.expand,
          children: [
            if (child != null) child,
            ValueListenableBuilder<double>(
              valueListenable:
                  GlobalScreenOverlayController.instance.blueLightFilter,
              builder: (context, filter, _) {
                if (filter <= 0.005) return const SizedBox.shrink();
                return IgnorePointer(
                  child: ColoredBox(
                    color: const Color(0xFFFF8F00).withOpacity(filter),
                  ),
                );
              },
            ),
          ],
        );
      },
      home: const LibraryScreen(),
    );
  }
}

enum _LibraryGroupMode { all, author, smart, direction }

class _LibraryRow {
  final bool isHeader;
  final String title;
  final String subtitle;
  final int count;
  final Book? book;

  const _LibraryRow.header(
    this.title,
    this.count, {
    this.subtitle = '',
  })  : isHeader = true,
        book = null;

  const _LibraryRow.book(Book this.book)
      : isHeader = false,
        title = '',
        subtitle = '',
        count = 0;
}

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen>
    with WidgetsBindingObserver {
  final SettingsService _settingsService = SettingsService();
  TranslatorSettings _settings = const TranslatorSettings();
  late final TranslatorService _translatorService;
  late final TranslationQueueController _queueController;

  int _tabIndex = 0;
  List<Book> _books = [];
  List<DictionaryEntry> _dictionary = [];
  final TextEditingController _dictSearchController = TextEditingController();
  final TextEditingController _librarySearchController =
      TextEditingController();
  _LibraryGroupMode _groupMode = _LibraryGroupMode.all;
  int _directionIndex = 0;
  final Set<String> _collapsedGroups = {};
  int _todayReadingSeconds = 0;

  bool _loading = true;
  bool _importing = false;
  // Текст прогресса импорта обновляется через notifier, чтобы частые
  // сообщения не перестраивали всю библиотеку (обложки не мерцают).
  final ValueNotifier<String?> _importStatusText = ValueNotifier(null);
  bool _autoSyncStarted = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _translatorService = TranslatorService(settings: _settings);
    _queueController = TranslationQueueController(
      db: BookDatabase.instance,
      translator: _translatorService,
    );
    _initAll();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      GlobalScreenOverlayController.instance.syncFromSystemBrightness();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      BookDatabase.instance.createAutoBackup(force: true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dictSearchController.dispose();
    _librarySearchController.dispose();
    _importStatusText.dispose();
    _queueController.stop();
    _queueController.dispose();
    super.dispose();
  }

  Future<void> _initAll() async {
    await GlobalScreenOverlayController.instance.syncFromSystemBrightness();
    final loadedSettings = await _settingsService.loadSettings();
    final restoredFromBackup =
        await BookDatabase.instance.restoreAutoBackupIfEmpty();
    final loadedBooks = await BookDatabase.instance.getBooks();
    final loadedDict = await BookDatabase.instance.getDictionaryEntries();
    final todayStat = await BookDatabase.instance.getTodayReadingStat();
    if (!mounted) return;
    _translatorService.settings = loadedSettings;
    _queueController.updateSettings(loadedSettings);
    setState(() {
      _settings = loadedSettings;
      _books = loadedBooks;
      _dictionary = loadedDict;
      _todayReadingSeconds = todayStat.seconds;
      _loading = false;
    });
    if (restoredFromBackup) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            duration: Duration(seconds: 4),
            content: Text(
              'Библиотека и прогресс восстановлены из локальной резервной копии',
            ),
          ),
        );
      });
    }
    _maybeRunAutoSync();
    ComicTranslationQueue.instance.init();
  }

  Future<void> _maybeRunAutoSync() async {
    if (_autoSyncStarted) return;
    _autoSyncStarted = true;
    try {
      final svc = SyncService.instance;
      await svc.load();
      if (!svc.isLoggedIn || !svc.autoSync) return;
      final result = await svc.syncNow();
      if (!mounted) return;
      if (result.ok) {
        await _reloadAll();
      }
    } catch (_) {
      // Автосинхронизация не должна мешать запуску приложения.
    }
  }

  Future<void> _reloadAll() async {
    final loadedBooks = await BookDatabase.instance.getBooks();
    final loadedDict = await BookDatabase.instance.getDictionaryEntries(
      query: _dictSearchController.text,
    );
    final todayStat = await BookDatabase.instance.getTodayReadingStat();
    if (!mounted) return;
    setState(() {
      _books = loadedBooks;
      _dictionary = loadedDict;
      _todayReadingSeconds = todayStat.seconds;
    });
  }

  Future<void> _openStats() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const StatsScreen()),
    );
    await _reloadAll();
  }

  Future<void> _publishBook(Book book) async {
    final svc = SyncService.instance;
    await svc.load();
    if (!mounted) return;
    if (!svc.isLoggedIn) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Войдите в аккаунт синхронизации в настройках, чтобы публиковать книги',
          ),
        ),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Опубликовать в общей библиотеке?'),
        content: Text(
          'Книга «${book.title}» станет доступна другим пользователям для '
          'скачивания (оригинал и перевод). Выгружаются только эта книга и её '
          'файлы — остальная библиотека никуда не уходит. Публикацию можно '
          'убрать в любой момент на вкладке «Общая».',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Опубликовать'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final statusNotifier = ValueNotifier<String>('Подготовка...');
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return AlertDialog(
          title: Text(
            book.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          content: ValueListenableBuilder<String>(
            valueListenable: statusNotifier,
            builder: (_, status, __) {
              return Row(
                children: [
                  const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      status,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
    try {
      await svc.publishBook(
        book.id,
        onStatus: (status) => statusNotifier.value = status,
      );
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Книга опубликована в общей библиотеке'),
        ),
      );
    } on SyncException catch (e) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось опубликовать: ${e.message}')),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Ошибка публикации: $e')),
      );
    } finally {
      statusNotifier.dispose();
    }
  }

  Future<void> _editBookMetadata(Book book) async {
    final titleCtrl = TextEditingController(text: book.title);
    final authorCtrl = TextEditingController(text: book.author);
    final seriesCtrl = TextEditingController(text: book.series);
    final indexCtrl = TextEditingController(
      text: book.seriesIndex > 0 ? '${book.seriesIndex}' : '',
    );
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Сведения о книге'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleCtrl,
                decoration: const InputDecoration(labelText: 'Название'),
              ),
              TextField(
                controller: authorCtrl,
                decoration: const InputDecoration(labelText: 'Автор'),
              ),
              TextField(
                controller: seriesCtrl,
                decoration: const InputDecoration(
                  labelText: 'Цикл (серия)',
                  hintText: 'Например: Ведьмак',
                ),
              ),
              TextField(
                controller: indexCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(
                  labelText: 'Номер в цикле',
                  hintText: '1, 2, 3...',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
    if (saved == true) {
      await BookDatabase.instance.updateBookMetadata(
        bookId: book.id,
        title: titleCtrl.text.trim().isEmpty
            ? book.title
            : titleCtrl.text.trim(),
        author: authorCtrl.text.trim(),
        series: seriesCtrl.text.trim(),
        seriesIndex: int.tryParse(indexCtrl.text.trim()) ?? 0,
      );
      await _reloadAll();
    }
    titleCtrl.dispose();
    authorCtrl.dispose();
    seriesCtrl.dispose();
    indexCtrl.dispose();
  }

  static bool _isSupportedImport(String lowerName) {
    return lowerName.endsWith('.txt') ||
        lowerName.endsWith('.fb2') ||
        lowerName.endsWith('.epub') ||
        lowerName.endsWith('.pdf') ||
        ComicParser.isComicFileName(lowerName);
  }

  static String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} ГБ';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).round()} МБ';
    }
    if (bytes >= 1024) return '${(bytes / 1024).round()} КБ';
    return '$bytes Б';
  }

  Future<void> _importBook() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: true,
        withData: false,
      );
      if (result == null || result.files.isEmpty) return;

      final picked = result.files;
      final supported = picked
          .where((f) => _isSupportedImport(f.name.toLowerCase()))
          .toList();
      final skipped = picked.length - supported.length;
      if (supported.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Выберите файлы форматов .pdf, .epub, .fb2, .txt, .cbz, .zip, .cbr или .rar',
            ),
          ),
        );
        return;
      }

      final total = supported.length;
      const bigWarnBytes = 250 * 1024 * 1024;
      final totalBytes = supported.fold<int>(0, (sum, f) => sum + f.size);
      if (totalBytes >= bigWarnBytes) {
        if (!mounted) return;
        final proceed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Большие файлы'),
            content: Text(
              'Выбрано файлов: $total (${_formatBytes(totalBytes)}).\n\n'
              'Импорт больших архивов может занять несколько минут и потребовать '
              'примерно ${_formatBytes(totalBytes * 2)} свободного места '
              '(копия файла и распакованные страницы). Продолжить?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('Импортировать'),
              ),
            ],
          ),
        );
        if (proceed != true) return;
      }

      _importStatusText.value = total == 1
          ? 'Подготовка...'
          : 'Импорт 1 из $total: ${supported.first.name}';
      setState(() => _importing = true);

      int imported = 0;
      final errors = <String>[];

      for (int i = 0; i < total; i++) {
        final file = supported[i];
        final lowerName = file.name.toLowerCase();
        final isComic = ComicParser.isComicFileName(lowerName);
        final prefix = total > 1 ? 'Импорт ${i + 1} из $total: ${file.name}' : null;
        _importStatusText.value = prefix ??
            (isComic ? 'Подготовка комикса...' : 'Чтение файла...');
        try {
          if (file.size > 1024 * 1024 * 1024) {
            throw Exception('файл слишком большой (максимум 1 ГБ)');
          }
          // Микросекунды + индекс, чтобы id не совпал при быстром импорте подряд.
          final bookId =
              '${DateTime.now().microsecondsSinceEpoch}${i % 100}';
          void report(String status) {
            _importStatusText.value =
                prefix == null ? status : '$prefix\n$status';
          }

          if (isComic) {
            final path = file.path;
            final ParsedComicBundle parsedComic;
            if (path != null && path.isNotEmpty) {
              // Большие тома читаем прямо с диска постранично — без
              // загрузки всего архива в память (иначе OOM на сотнях страниц).
              parsedComic = await ComicParser.parseFile(
                path: path,
                fileName: file.name,
                bookId: bookId,
                onProgress: report,
              );
            } else {
              final bytes = file.bytes;
              if (bytes == null) {
                throw Exception('Не удалось прочитать файл');
              }
              parsedComic = await ComicParser.parseBytes(
                bytes: bytes,
                fileName: file.name,
                bookId: bookId,
                onProgress: report,
              );
            }
            await BookDatabase.instance.insertComicWithPages(
              parsedComic.book,
              parsedComic.chapters,
              parsedComic.pages,
            );
          } else {
            final bytes = file.bytes ??
                (file.path != null
                    ? await File(file.path!).readAsBytes()
                    : null);
            if (bytes == null) {
              throw Exception('Не удалось прочитать файл');
            }
            final parsed = await BookParser.parse(
              bytes: bytes,
              bookId: bookId,
              fileName: file.name,
              onProgress: report,
            );
            await BookDatabase.instance.insertBookWithChapters(
              parsed.book,
              parsed.chapters,
              parsed.paragraphs,
            );
            // Сохраняем исходный файл для полного бэкапа на сервер.
            await BookDatabase.instance.saveOriginalFile(
              bookId,
              file.name,
              bytes,
            );
          }
          imported++;
        } catch (e) {
          errors.add('${file.name}: $e');
        }
      }

      await _reloadAll();
      if (!mounted) return;
      if (errors.isNotEmpty) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(
              imported > 0 ? 'Импорт завершён' : 'Не удалось импортировать',
            ),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Импортировано: $imported из $total'
                    '${skipped > 0 ? ', пропущено неподдерживаемых: $skipped' : ''}',
                  ),
                  const SizedBox(height: 10),
                  Flexible(
                    child: SingleChildScrollView(
                      child: Text(
                        errors.join('\n\n'),
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: Color(0xFFA89E93),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Понятно'),
              ),
            ],
          ),
        );
      } else {
        final parts = <String>['Импортировано: $imported'];
        if (skipped > 0) parts.add('пропущено: $skipped');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(parts.join(' • '))),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Ошибка импорта: $e')),
      );
    } finally {
      _importStatusText.value = null;
      if (mounted) {
        setState(() => _importing = false);
      }
    }
  }

  Future<void> _openSettings() async {
    final updated = await Navigator.of(context).push<TranslatorSettings>(
      MaterialPageRoute(
        builder: (_) => SettingsScreen(initialSettings: _settings),
      ),
    );
    if (!mounted) return;
    if (updated != null) {
      _translatorService.settings = updated;
      _queueController.updateSettings(updated);
      setState(() => _settings = updated);
    }
    await _reloadAll();
  }

  Future<void> _openDirectionCollection(_LibraryDirection dir) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => CollectionBrowseScreen(
          title: dir.title,
          subtitle: dir.subtitle,
          books: dir.books,
          accentColor: dir.accent,
          onOpenBook: _openBook,
        ),
      ),
    );
    await _reloadAll();
  }

  Future<void> _openBook(Book book) async {
    final latestBook = await BookDatabase.instance.getBookById(book.id) ?? book;
    if (!mounted) return;
    if (latestBook.format.toUpperCase() == 'PDF') {
      try {
        final docs = await getApplicationDocumentsDirectory();
        final pdfPath = p.join(
          docs.path,
          'originals',
          '${latestBook.id}.pdf',
        );
        if (await File(pdfPath).exists()) {
          if (!mounted) return;
          await Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => PdfReaderScreen(book: latestBook),
            ),
          );
          await _reloadAll();
          return;
        }
      } catch (_) {}
    }
    if (latestBook.isComic) {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ComicReaderScreen(
            book: latestBook,
            translatorService: _translatorService,
            initialSettings: _settings,
          ),
        ),
      );
    } else {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ReaderScreen(
            book: latestBook,
            queueController: _queueController,
            translatorService: _translatorService,
            settingsService: _settingsService,
            initialSettings: _settings,
            onSettingsChanged: (updated) {
              if (mounted) setState(() => _settings = updated);
            },
          ),
        ),
      );
    }
    await _reloadAll();
  }

  void _downloadFullBook(Book book, {bool forceRetranslate = false}) {
    final isOffline =
        _settings.engineMode == TranslationEngineMode.offlineLocal ||
            _settings.engineMode == TranslationEngineMode.offlineNeural;
    if (!isOffline &&
        !_settings.hasAnyOnlineKey &&
        !_settings.fallbackToOfflineOnError) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Подключите ИИ-провайдера или включите офлайн-словарь в настройках',
          ),
        ),
      );
      return;
    }

    _queueController.startTranslation(
      bookId: book.id,
      bookTitle: book.title,
      currentReadingChapter: 0,
      mode: TranslateMode.fullBook,
      forceRetranslate: forceRetranslate,
      targetLanguage: _settings.targetLanguage,
    );

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          forceRetranslate
              ? 'Запущен повторный перевод всей книги «${book.title}»'
              : 'Запущен фоновый перевод всей книги «${book.title}»',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _confirmRetranslateFullBook(Book book) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Перевести всю книгу заново?'),
        content: Text(
          'Старый перевод книги «${book.title}» будет очищен и выполнен заново с самого начала.',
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
    if (confirmed == true) {
      _downloadFullBook(book, forceRetranslate: true);
    }
  }

  Future<void> _deleteBook(Book book) async {
    if (_queueController.currentProgress.isRunning &&
        _queueController.currentProgress.activeBookId == book.id) {
      _queueController.stop();
    }
    await BookDatabase.instance.deleteBook(book.id);
    await _reloadAll();
  }

  Future<void> _deleteDictEntry(DictionaryEntry entry) async {
    if (entry.id == null) return;
    await BookDatabase.instance.deleteDictionaryEntry(entry.id!);
    await _reloadAll();
  }

  List<Color> _coverGradientForTitle(String title) {
    final palettes = <List<Color>>[
      [const Color(0xFF4A2E1B), const Color(0xFF23150C)],
      [const Color(0xFF1F363D), const Color(0xFF101D21)],
      [const Color(0xFF3B2338), const Color(0xFF1C101A)],
      [const Color(0xFF283828), const Color(0xFF131C13)],
    ];
    final idx = title.runes.fold<int>(0, (acc, r) => acc + r) % palettes.length;
    return palettes[idx];
  }

  Widget _buildBookCoverCard(Book book, Color accent) {
    const double width = 64;
    const double height = 92;

    if (book.coverPath.isNotEmpty) {
      final coverFile = File(book.coverPath);
      if (coverFile.existsSync()) {
        return Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            color: const Color(0xFF1B1714),
            borderRadius: BorderRadius.circular(10),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.45),
                blurRadius: 8,
                offset: const Offset(2, 4),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.file(
              coverFile,
              width: width,
              height: height,
              fit: BoxFit.cover,
              cacheWidth: 200,
              gaplessPlayback: true,
              errorBuilder: (_, __, ___) =>
                  _buildStyledCoverPlaceholder(book, accent, width, height),
            ),
          ),
        );
      }
    }

    if (book.coverBase64 != null && book.coverBase64!.isNotEmpty) {
      try {
        final bytes = base64Decode(book.coverBase64!);
        return Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.45),
                blurRadius: 8,
                offset: const Offset(2, 4),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.memory(
              bytes,
              width: width,
              height: height,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, __, ___) =>
                  _buildStyledCoverPlaceholder(book, accent, width, height),
            ),
          ),
        );
      } catch (_) {}
    }
    return _buildStyledCoverPlaceholder(book, accent, width, height);
  }

  Widget _buildStyledCoverPlaceholder(
    Book book,
    Color accent,
    double width,
    double height,
  ) {
    final grad = _coverGradientForTitle(book.title);
    return Container(
      width: width,
      height: height,
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: grad,
        ),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: accent.withOpacity(0.35)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.4),
            blurRadius: 8,
            offset: const Offset(2, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Icon(
                book.format.toUpperCase() == 'PDF'
                    ? Icons.picture_as_pdf
                    : (book.format.toUpperCase() == 'CBZ' ||
                            book.format.toUpperCase() == 'CBR'
                        ? Icons.photo_library_outlined
                        : Icons.auto_stories),
                size: 13,
                color: accent,
              ),
              Text(
                book.format.toUpperCase(),
                style: TextStyle(
                  fontSize: 8,
                  fontWeight: FontWeight.w800,
                  color: accent,
                ),
              ),
            ],
          ),
          Text(
            book.title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w700,
              height: 1.15,
              color: Color(0xFFF3ECE4),
            ),
          ),
          Container(
            height: 2,
            width: 22,
            color: accent.withOpacity(0.75),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Icon(
              _tabIndex == 0
                  ? Icons.auto_stories
                  : (_tabIndex == 1 ? Icons.bookmark_border : Icons.public),
              color: accent,
              size: 22,
            ),
            const SizedBox(width: 8),
            Text(
              _tabIndex == 0
                  ? 'TransReader'
                  : (_tabIndex == 1
                      ? 'Словарь (${_dictionary.length})'
                      : 'Общая библиотека'),
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.insights_outlined),
            tooltip: 'Статистика чтения',
            onPressed: _openStats,
          ),
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: 'Настройки переводчика',
            onPressed: _openSettings,
          ),
        ],
      ),
      floatingActionButton: _tabIndex == 0
          ? FloatingActionButton.extended(
              onPressed: _importing ? null : _importBook,
              icon: _importing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Color(0xFF191613),
                      ),
                    )
                  : const Icon(Icons.add),
              label: Text(
                _importing ? 'Загрузка...' : 'Добавить книги',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            )
          : null,
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFF211C18),
        indicatorColor: accent.withOpacity(0.22),
        selectedIndex: _tabIndex,
        onDestinationSelected: (idx) {
          setState(() => _tabIndex = idx);
          _reloadAll();
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.menu_book_outlined),
            selectedIcon: Icon(Icons.menu_book),
            label: 'Библиотека',
          ),
          NavigationDestination(
            icon: Icon(Icons.bookmarks_outlined),
            selectedIcon: Icon(Icons.bookmarks),
            label: 'Словарь',
          ),
          NavigationDestination(
            icon: Icon(Icons.public_outlined),
            selectedIcon: Icon(Icons.public),
            label: 'Общая',
          ),
        ],
      ),
      body: StreamBuilder<TranslationProgress>(
        stream: _queueController.progressStream,
        initialData: _queueController.currentProgress,
        builder: (context, snapshot) {
          final p = snapshot.data ?? const TranslationProgress();
          final hasActiveBanner = _importing ||
              p.isRunning ||
              p.isPausedOffline ||
              p.rateLimitWaitSeconds > 0 ||
              p.errorMessage != null;

          return Column(
            children: [
              if (hasActiveBanner)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2B241E),
                    border: Border(
                      bottom: BorderSide(
                        color: accent.withOpacity(0.25),
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      if (_importing) ...[
                        SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: accent,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: ValueListenableBuilder<String?>(
                            valueListenable: _importStatusText,
                            builder: (context, status, _) => Text(
                              status ?? 'Импорт...',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                color: Color(0xFFF3ECE4),
                              ),
                            ),
                          ),
                        ),
                      ] else ...[
                        if (p.errorMessage != null)
                          const Icon(
                            Icons.error_outline,
                            color: Colors.redAccent,
                            size: 18,
                          )
                        else
                          SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: accent,
                            ),
                          ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            p.errorMessage != null
                                ? 'Ошибка перевода «${p.activeBookTitle}»: ${p.errorMessage}'
                                : p.isPausedOffline
                                    ? 'Нет сети — перевод «${p.activeBookTitle}» на паузе...'
                                    : p.rateLimitWaitSeconds > 0
                                        ? 'Фоновый перевод «${p.activeBookTitle}»: ждём квоту ${p.rateLimitWaitSeconds} сек...'
                                        : 'Скачивается «${p.activeBookTitle}» — гл. ${p.currentChapter}/${p.totalChaptersInJob} (${p.translatedParagraphsInChapter}/${p.totalParagraphsInChapter})',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: p.errorMessage != null
                                  ? Colors.redAccent
                                  : const Color(0xFFF3ECE4),
                            ),
                          ),
                        ),
                        if (p.isRunning || p.rateLimitWaitSeconds > 0)
                          TextButton(
                            onPressed: _queueController.stop,
                            child: const Text('Стоп'),
                          ),
                      ],
                    ],
                  ),
                ),
              AnimatedBuilder(
                animation: ComicTranslationQueue.instance,
                builder: (context, _) {
                  final qs = ComicTranslationQueue.instance.state;
                  if (!qs.isRunning) return const SizedBox.shrink();
                  final progressText = qs.sessionTotal > 0
                      ? 'Перевод комикса: ${qs.sessionDone}/${qs.sessionTotal}'
                      : 'Перевод комикса';
                  final pageText = qs.activePageNumber > 0
                      ? ' • стр. ${qs.activePageNumber} из ${qs.totalPages}'
                      : '';
                  final stageText =
                      qs.stage.isNotEmpty ? ' • ${qs.stage}' : '';
                  return Container(
                    width: double.infinity,
                    padding: const EdgeInsets.only(left: 14, right: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFF2B241E),
                      border: Border(
                        bottom: BorderSide(color: accent.withOpacity(0.15)),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.translate, size: 16, color: accent),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '$progressText$pageText$stageText',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFFF3ECE4),
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: () =>
                              ComicTranslationQueue.instance.pause(),
                          child: const Text('Стоп'),
                        ),
                      ],
                    ),
                  );
                },
              ),
              Expanded(
                child: _loading
                    ? Center(child: CircularProgressIndicator(color: accent))
                    : _tabIndex == 0
                        ? _buildLibraryTab(accent, p)
                        : _tabIndex == 1
                            ? _buildDictionaryTab(accent)
                            : SharedLibraryTab(
                                onImported: () async {
                                  await _reloadAll();
                                  if (mounted) {
                                    setState(() => _tabIndex = 0);
                                  }
                                },
                              ),
              ),
            ],
          );
        },
      ),
    );
  }

  static int _naturalCompare(String a, String b) {
    final ra = RegExp(r'(\d+|\D+)').allMatches(a.toLowerCase());
    final rb = RegExp(r'(\d+|\D+)').allMatches(b.toLowerCase());
    final la = ra.map((m) => m.group(0)!).toList();
    final lb = rb.map((m) => m.group(0)!).toList();
    final len = la.length < lb.length ? la.length : lb.length;
    for (int i = 0; i < len; i++) {
      final sa = la[i];
      final sb = lb[i];
      final na = int.tryParse(sa);
      final nb = int.tryParse(sb);
      if (na != null && nb != null) {
        if (na != nb) return na.compareTo(nb);
      } else {
        final cmp = sa.compareTo(sb);
        if (cmp != 0) return cmp;
      }
    }
    return la.length.compareTo(lb.length);
  }

  /// Название «серии» для умной группировки: явный цикл из метаданных,
  /// иначе название книги без хвостового тома/номера/года.
  static String _smartGroupTitle(Book book) {
    final series = book.series.trim();
    if (series.isNotEmpty) return series;
    final title = book.title.trim();
    if (title.isEmpty) return 'Без названия';
    var t = title;
    // Скобки в конце: (1), [Том 2], (Vol. 3), (2020)
    t = t.replaceAll(
      RegExp(
        r'\s*[\(\[\{]\s*(?:том|vol\.?|volume|v\.?|выпуск|часть|part|book|книга|chapter|ch\.?|глава|№|#)?\s*\d+(?:\s*[-–]\s*\d+)?(?:\s*[-–]\s*\d{4})?\s*[\)\]\}]\s*$',
        caseSensitive: false,
      ),
      '',
    );
    // Явный номер после пробела: «Berserk v01», «Том 3», «Chapter 5», «#12»
    t = t.replaceAll(
      RegExp(
        r'\s+(?:том|vol\.?|volume|v\.?|выпуск|часть|part|book|книга|chapter|ch\.?|глава|№|#)\s*\.?\s*\d+(?:\s*[-–]\s*\d+)?\s*$',
        caseSensitive: false,
      ),
      '',
    );
    // Номер через разделитель: «Berserk - 001», «Berserk_12», «Berserk: 3»
    t = t.replaceAll(RegExp(r'\s*[-–—_:]\s*\d{1,4}\s*$'), '');
    // Номер через пробел: «Berserk 001»
    t = t.replaceAll(RegExp(r'\s+\d{1,4}\s*$'), '');
    t = t.replaceAll(RegExp(r'[\s\-–—_:\(\[\{]+$'), '').trim();
    if (t.isEmpty || t.length < 2) return title;
    if (RegExp(
      r'^(?:том|выпуск|часть|глава|книга|chapter|ch|vol|volume|part|book|v)(?:\s|\.|$)',
      caseSensitive: false,
    ).hasMatch(t)) {
      return title;
    }
    return t;
  }

  static String _authorsOf(List<Book> list) {
    final authors = <String>{};
    for (final b in list) {
      final a = b.author.trim();
      if (a.isNotEmpty) authors.add(a);
    }
    return authors.join(', ');
  }

  static String _plural(int n, String one, String few, String many) {
    final m10 = n.abs() % 10;
    final m100 = n.abs() % 100;
    if (m10 == 1 && m100 != 11) return one;
    if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return few;
    return many;
  }

  static String _formatsOf(List<Book> list) {
    final set = <String>{};
    for (final b in list) {
      final f = b.format.trim().toUpperCase();
      if (f.isNotEmpty) set.add(f);
    }
    final arr = set.toList()..sort();
    return arr.join(', ');
  }

  static int _avgProgressPercent(List<Book> list) {
    if (list.isEmpty) return 0;
    final sum = list.fold<double>(
      0,
      (acc, b) => acc + b.readingProgressPercent,
    );
    return (sum / list.length * 100).round().clamp(0, 100);
  }

  static String _authorsSummary(List<Book> list, {int limit = 3}) {
    final authors = <String>[];
    for (final b in list) {
      final a = b.author.trim();
      if (a.isNotEmpty && !authors.contains(a)) authors.add(a);
    }
    if (authors.isEmpty) return '';
    if (authors.length <= limit) return authors.join(', ');
    return '${authors.take(limit).join(', ')} и ещё ${authors.length - limit}';
  }

  String _literatureAnnotation(List<Book> list) {
    if (list.isEmpty) {
      return 'Полка литературы пока пуста. Добавьте книги в форматах FB2, EPUB, '
          'TXT или PDF — они появятся здесь.';
    }
    final n = list.length;
    final formats = _formatsOf(list);
    final authors = _authorsSummary(list);
    final avg = _avgProgressPercent(list);
    final finished =
        list.where((b) => b.readingProgressPercent >= 0.995).length;
    final out = StringBuffer()
      ..write('$n ${_plural(n, 'книга', 'книги', 'книг')}');
    if (formats.isNotEmpty) out.write(' • $formats');
    out.write('. Художественные и нон-фикшн тексты');
    if (authors.isNotEmpty) out.write(' от авторов: $authors');
    out.write('. Средний прогресс коллекции — $avg%');
    if (finished > 0) {
      out.write(', дочитано до конца: $finished');
    }
    out.write('.');
    return out.toString();
  }

  String _graphicsAnnotation(List<Book> list) {
    if (list.isEmpty) {
      return 'Графических произведений пока нет. Добавьте комиксы или мангу '
          '(.cbz, .cbr, .zip, .rar) — они появятся здесь.';
    }
    final n = list.length;
    final formats = _formatsOf(list);
    final authors = _authorsSummary(list);
    final avg = _avgProgressPercent(list);
    final pages = list.fold<int>(0, (acc, b) => acc + b.totalPages);
    final out = StringBuffer()
      ..write('Комиксы, манга и графические романы — $n '
          '${_plural(n, 'выпуск', 'выпуска', 'выпусков')}');
    if (pages > 0) {
      out.write(', всего $pages ${_plural(pages, 'страница', 'страницы', 'страниц')}');
    }
    if (formats.isNotEmpty) out.write(' • $formats');
    out.write('.');
    if (authors.isNotEmpty) out.write(' Авторы: $authors.');
    out.write(' Средний прогресс чтения — $avg%.');
    return out.toString();
  }

  List<_LibraryDirection> _buildDirections(List<Book> books) {
    final lit = books.where((b) => !b.isComic).toList();
    final art = books.where((b) => b.isComic).toList();
    final dirs = <_LibraryDirection>[
      _LibraryDirection(
        key: 'lit',
        title: 'Литература',
        subtitle: 'Тексты, романы, нон-фикшн',
        annotation: _literatureAnnotation(lit),
        books: lit,
        icon: Icons.auto_stories_outlined,
        gradient: const [Color(0xFF3D2A1C), Color(0xFF1A1511)],
        accent: const Color(0xFFE39A4A),
      ),
      _LibraryDirection(
        key: 'art',
        title: 'Графические произведения',
        subtitle: 'Комиксы, манга, графические романы',
        annotation: _graphicsAnnotation(art),
        books: art,
        icon: Icons.photo_library_outlined,
        gradient: const [Color(0xFF1D2D3F), Color(0xFF12171E)],
        accent: const Color(0xFF6DB3E8),
      ),
    ];
    // Пустые направления не показываем, чтобы колода не крутила пустышки.
    return dirs.where((d) => d.books.isNotEmpty).toList();
  }

  String _groupStateKey(String title) => '${_groupMode.name}|$title';

  List<_LibraryRow> _buildLibraryRows(List<Book> books) {
    final rows = <_LibraryRow>[];
    if (_groupMode == _LibraryGroupMode.all) {
      for (final b in books) {
        rows.add(_LibraryRow.book(b));
      }
      return rows;
    }

    void addGroup(String title, List<Book> list, {String subtitle = ''}) {
      rows.add(_LibraryRow.header(title, list.length, subtitle: subtitle));
      if (_collapsedGroups.contains(_groupStateKey(title))) return;
      for (final b in list) {
        rows.add(_LibraryRow.book(b));
      }
    }

    if (_groupMode == _LibraryGroupMode.smart) {
      final groups = <String, List<Book>>{};
      for (final b in books) {
        groups.putIfAbsent(_smartGroupTitle(b), () => []).add(b);
      }
      final multiKeys = groups.keys
          .where((k) => groups[k]!.length > 1)
          .toList()
        ..sort((a, b) {
          final c = groups[b]!.length.compareTo(groups[a]!.length);
          if (c != 0) return c;
          return _naturalCompare(a, b);
        });
      final singles = <Book>[];
      for (final key in multiKeys) {
        final list = groups[key]!
          ..sort((a, b) {
            final i = a.seriesIndex.compareTo(b.seriesIndex);
            if (i != 0) return i;
            return _naturalCompare(a.title, b.title);
          });
        addGroup(key, list, subtitle: _authorsOf(list));
      }
      for (final key in groups.keys) {
        if (groups[key]!.length == 1) singles.add(groups[key]!.first);
      }
      if (singles.isNotEmpty) {
        singles.sort((a, b) => _naturalCompare(a.title, b.title));
        final byLetter = <String, List<Book>>{};
        for (final b in singles) {
          final title = b.title.trim();
          final ch = title.isEmpty ? '#' : title[0].toUpperCase();
          final isLetter = ch.toLowerCase() != ch.toUpperCase();
          byLetter.putIfAbsent(isLetter ? ch : '#', () => []).add(b);
        }
        final letters = byLetter.keys.toList()
          ..sort((a, b) {
            if (a == '#') return 1;
            if (b == '#') return -1;
            return a.compareTo(b);
          });
        for (final letter in letters) {
          addGroup('Одиночные: $letter', byLetter[letter]!);
        }
      }
      return rows;
    }

    final isAuthor = _groupMode == _LibraryGroupMode.author;
    const noAuthor = 'Без автора';
    const noSeries = 'Вне циклов';
    final groups = <String, List<Book>>{};
    for (final b in books) {
      final key = isAuthor
          ? (b.author.trim().isEmpty ? noAuthor : b.author.trim())
          : (b.series.trim().isEmpty ? noSeries : b.series.trim());
      groups.putIfAbsent(key, () => []).add(b);
    }
    final keys = groups.keys.toList()
      ..sort((a, b) {
        final aEmpty = isAuthor ? a == noAuthor : a == noSeries;
        final bEmpty = isAuthor ? b == noAuthor : b == noSeries;
        if (aEmpty != bEmpty) return aEmpty ? 1 : -1;
        return a.toLowerCase().compareTo(b.toLowerCase());
      });

    for (final key in keys) {
      final list = groups[key]!;
      if (isAuthor) {
        list.sort((a, b) {
          final s = a.series
              .trim()
              .toLowerCase()
              .compareTo(b.series.trim().toLowerCase());
          if (s != 0) return s;
          final i = a.seriesIndex.compareTo(b.seriesIndex);
          if (i != 0) return i;
          return _naturalCompare(a.title, b.title);
        });
      } else {
        list.sort((a, b) {
          final i = a.seriesIndex.compareTo(b.seriesIndex);
          if (i != 0) return i;
          return _naturalCompare(a.title, b.title);
        });
      }
      addGroup(
        key,
        list,
        subtitle: isAuthor ? '' : _authorsOf(list),
      );
    }
    return rows;
  }

  String _formatTodayReading(int seconds) {
    if (seconds <= 0) return '';
    if (seconds < 60) return 'меньше минуты';
    final m = seconds ~/ 60;
    if (m < 60) return '$m мин';
    final h = m ~/ 60;
    final rest = m % 60;
    return rest > 0 ? '$h ч $rest мин' : '$h ч';
  }

  Widget _buildLibraryHeader(Color accent, List<Book> visibleBooks) {
    final total = _books.length;
    final shown = visibleBooks.length;
    final todayText = _formatTodayReading(_todayReadingSeconds);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _librarySearchController,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: 'Поиск по названию, автору, циклу...',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _librarySearchController.text.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _librarySearchController.clear();
                        setState(() {});
                      },
                    )
                  : null,
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _groupChip('Тип', _LibraryGroupMode.direction, accent),
                const SizedBox(width: 6),
                _groupChip('Авторы', _LibraryGroupMode.author, accent),
                const SizedBox(width: 6),
                _groupChip('Циклы', _LibraryGroupMode.smart, accent),
                const SizedBox(width: 6),
                _groupChip('Все', _LibraryGroupMode.all, accent),
              ],
            ),
          ),
          if (todayText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.schedule, size: 13, color: accent),
                  const SizedBox(width: 4),
                  Text(
                    'Сегодня прочитано: $todayText',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: Color(0xFFA89E93),
                    ),
                  ),
                ],
              ),
            ),
          if (_librarySearchController.text.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'Найдено: $shown из $total',
                style: const TextStyle(
                  fontSize: 11.5,
                  color: Color(0xFFA89E93),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _groupChip(String label, _LibraryGroupMode mode, Color accent) {
    final selected = _groupMode == mode;
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () => setState(() => _groupMode = mode),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? accent.withOpacity(0.2)
              : const Color(0xFF241F1B),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected ? accent : Colors.white.withOpacity(0.1),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? accent : const Color(0xFFF3ECE4),
          ),
        ),
      ),
    );
  }

  Widget _buildLibraryTab(Color accent, TranslationProgress p) {
    if (_books.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.menu_book,
                size: 68,
                color: accent,
              ),
              const SizedBox(height: 14),
              const Text(
                'Ваша библиотека пуста',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFFF3ECE4),
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'Нажмите «Добавить книги» — можно выбрать сразу несколько книг (.pdf, .epub, .fb2, .txt) и комиксов (.cbz, .zip, .cbr, .rar)',
                textAlign: TextAlign.center,
                style: TextStyle(color: Color(0xFFA89E93)),
              ),
            ],
          ),
        ),
      );
    }

    final query = _librarySearchController.text.trim().toLowerCase();
    final filtered = query.isEmpty
        ? _books
        : _books.where((b) {
            return b.title.toLowerCase().contains(query) ||
                b.author.toLowerCase().contains(query) ||
                b.series.toLowerCase().contains(query);
          }).toList();
    if (_groupMode == _LibraryGroupMode.direction) {
      final dirs = _buildDirections(filtered);
      if (dirs.isEmpty) {
        return Column(
          children: [
            _buildLibraryHeader(accent, filtered),
            Expanded(
              child: Center(
                child: Text(
                  'Ничего не найдено по запросу «${_librarySearchController.text.trim()}»',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Color(0xFFA89E93)),
                ),
              ),
            ),
          ],
        );
      }
      final activeIndex = _directionIndex % dirs.length;
      final active = dirs[activeIndex];
      return Column(
        children: [
          _buildLibraryHeader(accent, filtered),
          Expanded(
            child: CustomScrollView(
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                  sliver: SliverToBoxAdapter(
                    child: _DirectionDeck(
                      key: const ValueKey('library_direction_deck'),
                      directions: dirs,
                      activeIndex: activeIndex,
                      accent: accent,
                      onChanged: (i) =>
                          setState(() => _directionIndex = i),
                      onOpen: () => _openDirectionCollection(active),
                      coverBuilder: (book) =>
                          _buildBookCoverCard(book, accent),
                    ),
                  ),
                ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 92),
                  sliver: SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (context, i) => _buildBookCard(
                        active.books[i],
                        accent,
                        p,
                      ),
                      childCount: active.books.length,
                      addAutomaticKeepAlives: false,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    final rows = _buildLibraryRows(filtered);

    return Column(
      children: [
        _buildLibraryHeader(accent, filtered),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Text(
                    'Ничего не найдено по запросу «${_librarySearchController.text.trim()}»',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFFA89E93)),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 92),
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final row = rows[index];
                    if (row.isHeader) {
                      return _buildGroupHeader(row, accent);
                    }
                    return _buildBookCard(row.book!, accent, p);
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildGroupHeader(_LibraryRow row, Color accent) {
    final collapsed = _collapsedGroups.contains(_groupStateKey(row.title));
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () {
        setState(() {
          final key = _groupStateKey(row.title);
          if (!_collapsedGroups.add(key)) _collapsedGroups.remove(key);
        });
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 3,
              height: row.subtitle.isEmpty ? 18 : 30,
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    row.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFF3ECE4),
                    ),
                  ),
                  if (row.subtitle.isNotEmpty)
                    Text(
                      row.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: Color(0xFFA89E93),
                      ),
                    ),
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: accent.withOpacity(0.14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '${row.count}',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: accent,
                ),
              ),
            ),
            const SizedBox(width: 4),
            Icon(
              collapsed ? Icons.chevron_right : Icons.expand_more,
              size: 20,
              color: const Color(0xFFA89E93),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBookCard(Book book, Color accent, TranslationProgress p) {
    final isThisDownloading =
        (p.isRunning || p.rateLimitWaitSeconds > 0) &&
            p.activeBookId == book.id;

    final pct = (book.readingProgressPercent * 100).round().clamp(0, 100);

    final cardBody = Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openBook(book),
        onLongPress: () => _editBookMetadata(book),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _buildBookCoverCard(book, accent),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      book.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 15.5,
                        color: Color(0xFFF3ECE4),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      book.author.isNotEmpty ? book.author : 'Автор не указан',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: book.author.isNotEmpty
                            ? const Color(0xFFD98A3C)
                            : const Color(0xFFA89E93),
                      ),
                    ),
                    if (book.series.trim().isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Icon(
                            Icons.collections_bookmark_outlined,
                            size: 12,
                            color: accent.withOpacity(0.85),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              '${book.series.trim()}'
                              '${book.seriesIndex > 0 ? ' • #${book.seriesIndex}' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: accent.withOpacity(0.9),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(
                      isThisDownloading
                          ? 'Переводится: гл. ${p.currentChapter} (${p.translatedParagraphsInChapter}/${p.totalParagraphsInChapter})'
                          : book.isComic
                              ? '${book.format.toUpperCase()} • Стр. ${(book.lastPageIndex + 1).clamp(1, book.totalPages > 0 ? book.totalPages : 1)}/${book.totalPages} • $pct%'
                              : '${book.format.toUpperCase()} • Гл. ${book.lastChapterIndex + 1}/${book.totalChapters} • $pct%',
                      style: TextStyle(
                        color: isThisDownloading
                            ? accent
                            : const Color(0xFFA89E93),
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: book.readingProgressPercent,
                        minHeight: 4,
                        backgroundColor: Colors.white10,
                        color: accent,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              if (isThisDownloading)
                IconButton(
                  tooltip: 'Остановить загрузку',
                  icon: Icon(
                    Icons.stop_circle_outlined,
                    color: accent,
                  ),
                  onPressed: _queueController.stop,
                )
              else ...[
                if (!book.isComic)
                  IconButton(
                    tooltip: 'Скачать / доперевести книгу',
                    icon: Icon(
                      Icons.cloud_download_outlined,
                      color: accent,
                    ),
                    onPressed: () => _downloadFullBook(book),
                  ),
                PopupMenuButton<String>(
                  icon: const Icon(
                    Icons.more_vert,
                    color: Color(0xFFA89E93),
                  ),
                  onSelected: (value) {
                    if (value == 'retranslate') {
                      _confirmRetranslateFullBook(book);
                    } else if (value == 'publish') {
                      _publishBook(book);
                    } else if (value == 'metadata') {
                      _editBookMetadata(book);
                    } else if (value == 'delete') {
                      _deleteBook(book);
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'publish',
                      child: Row(
                        children: [
                          Icon(Icons.public, size: 18),
                          SizedBox(width: 8),
                          Text('В общую библиотеку'),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'metadata',
                      child: Row(
                        children: [
                          Icon(Icons.edit_outlined, size: 18),
                          SizedBox(width: 8),
                          Text('Сведения о книге'),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'retranslate',
                      child: Row(
                        children: [
                          Icon(Icons.refresh, size: 18),
                          SizedBox(width: 8),
                          Text('Перевести заново'),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'delete',
                      child: Row(
                        children: [
                          Icon(Icons.delete_outline,
                              size: 18, color: Colors.redAccent),
                          SizedBox(width: 8),
                          Text('Удалить книгу'),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );

    return TweenAnimationBuilder<double>(
      key: ValueKey('book_anim_${book.id}'),
      tween: Tween(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, 8 * (1 - t)),
            child: child,
          ),
        );
      },
      child: cardBody,
    );
  }

  Widget _buildDictionaryTab(Color accent) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
          child: TextField(
            controller: _dictSearchController,
            onChanged: (_) => _reloadAll(),
            decoration: InputDecoration(
              hintText: 'Поиск по словам и переводам...',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _dictSearchController.text.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _dictSearchController.clear();
                        _reloadAll();
                      },
                    )
                  : null,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
            ),
          ),
        ),
        Expanded(
          child: _dictionary.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.bookmarks_outlined,
                          size: 64,
                          color: accent,
                        ),
                        const SizedBox(height: 14),
                        const Text(
                          'Словарь пока пуст',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFF3ECE4),
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Выделите любое слово или фразу при чтении книги и нажмите «В словарь»',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Color(0xFFA89E93)),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                  itemCount: _dictionary.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final item = _dictionary[index];
                    return Card(
                      child: ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        title: Text(
                          item.sourceText,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                            color: accent,
                          ),
                        ),
                        subtitle: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.translatedText,
                                style: const TextStyle(
                                  fontSize: 15,
                                  color: Color(0xFFF3ECE4),
                                ),
                              ),
                              if (item.bookTitle.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(
                                  'Книга: ${item.bookTitle}',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFFA89E93),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        onLongPress: () {
                          Clipboard.setData(
                            ClipboardData(
                              text:
                                  '${item.sourceText} — ${item.translatedText}',
                            ),
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              duration: Duration(seconds: 1),
                              content: Text('Скопировано в буфер обмена'),
                            ),
                          );
                        },
                        trailing: IconButton(
                          tooltip: 'Удалить из словаря',
                          icon: const Icon(
                            Icons.delete_outline,
                            color: Color(0xFFA89E93),
                          ),
                          onPressed: () => _deleteDictEntry(item),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// Направление коллекции в библиотеке (литература / графические произведения).
class _LibraryDirection {
  final String key;
  final String title;
  final String subtitle;
  final String annotation;
  final List<Book> books;
  final IconData icon;
  final List<Color> gradient;
  final Color accent;

  const _LibraryDirection({
    required this.key,
    required this.title,
    required this.subtitle,
    required this.annotation,
    required this.books,
    required this.icon,
    required this.gradient,
    required this.accent,
  });
}

/// Колода направлений: карточки «перетасовываются» тем же движением,
/// что и перелистывание комикса, а при остановке сверху появляется
/// название коллекции и её краткое описание.
class _DirectionDeck extends StatefulWidget {
  final List<_LibraryDirection> directions;
  final int activeIndex;
  final Color accent;
  final ValueChanged<int> onChanged;
  final VoidCallback onOpen;
  final Widget Function(Book book) coverBuilder;

  const _DirectionDeck({
    super.key,
    required this.directions,
    required this.activeIndex,
    required this.accent,
    required this.onChanged,
    required this.onOpen,
    required this.coverBuilder,
  });

  @override
  State<_DirectionDeck> createState() => _DirectionDeckState();
}

class _DirectionDeckState extends State<_DirectionDeck>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  final ValueNotifier<double> _dragOffset = ValueNotifier<double>(0.0);
  bool _animating = false;
  int _targetIndex = 0;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 620),
    );
    _controller.addStatusListener((status) {
      if (status != AnimationStatus.completed) return;
      final target = _targetIndex;
      _animating = false;
      _controller.value = 0;
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      widget.onChanged(target);
    });
    // Автоматически перемешиваем колоду при входе в раздел.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(milliseconds: 240), () {
        if (mounted) _shuffle();
      });
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _dragOffset.dispose();
    super.dispose();
  }

  void _shuffle({bool forward = true}) {
    if (_animating || _controller.isAnimating) return;
    final n = widget.directions.length;
    if (n < 2) return;
    final current = widget.activeIndex.clamp(0, n - 1).toInt();
    _targetIndex = forward ? (current + 1) % n : (current - 1 + n) % n;
    _animating = true;
    _controller.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    final dirs = widget.directions;
    if (dirs.isEmpty) return const SizedBox.shrink();
    final n = dirs.length;
    final active = widget.activeIndex.clamp(0, n - 1).toInt();
    final activeDir = dirs[active];
    final canShuffle = n > 1;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 320),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, anim) {
            return FadeTransition(
              opacity: anim,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, 0.22),
                  end: Offset.zero,
                ).animate(anim),
                child: child,
              ),
            );
          },
          child: Column(
            key: ValueKey('dir_title_${activeDir.key}'),
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(activeDir.icon, size: 18, color: activeDir.accent),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      activeDir.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFFF3ECE4),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                activeDir.subtitle,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 11.5,
                  color: Color(0xFFA89E93),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onOpen,
          onHorizontalDragStart: (_) {
            if (!_animating) _dragOffset.value = 0;
          },
          onHorizontalDragUpdate: (details) {
            if (_animating || !canShuffle) return;
            _dragOffset.value = (_dragOffset.value + details.delta.dx)
                .clamp(-220.0, 220.0);
          },
          onHorizontalDragEnd: (details) {
            final dx = _dragOffset.value;
            final vx = details.velocity.pixelsPerSecond.dx;
            _dragOffset.value = 0;
            if (_animating || !canShuffle) return;
            if (dx < -36 || vx < -350) {
              _shuffle(forward: true);
            } else if (dx > 36 || vx > 350) {
              _shuffle(forward: false);
            }
          },
          onHorizontalDragCancel: () => _dragOffset.value = 0,
          child: SizedBox(
            height: 196,
            child: LayoutBuilder(
              builder: (context, c) {
                final cardW = math.min(c.maxWidth - 28, 340.0);
                const cardH = 176.0;
                // Карточки строим один раз на билд, чтобы анимация не
                // пересоздавала деревья обложек на каждом кадре.
                final cardWidgets = List<Widget>.generate(n, (depth) {
                  final dir = dirs[(active + depth) % n];
                  return _DirectionCard(
                    direction: dir,
                    width: cardW,
                    height: cardH,
                    darkness: 0,
                    coverBuilder: widget.coverBuilder,
                  );
                });
                return AnimatedBuilder(
                  animation: Listenable.merge([_controller, _dragOffset]),
                  builder: (context, _) {
                    final p = _controller.value;
                    final animating = _animating && canShuffle;
                    final drag =
                        (_dragOffset.value / cardW).clamp(-1.0, 1.0);
                    final out = animating
                        ? Curves.easeInCubic
                            .transform((p / 0.62).clamp(0.0, 1.0))
                        : 0.0;
                    final rise = animating
                        ? Curves.easeOutCubic
                            .transform(((p - 0.18) / 0.82).clamp(0.0, 1.0))
                        : 0.0;
                    final children = <Widget>[];
                    // Рисуем от самой глубокой карты к верхней.
                    for (var depth = n - 1; depth >= 0; depth--) {
                      double scale;
                      double dy;
                      double darkness;
                      double tx = 0;
                      double rot = 0;
                      double opacity = 1;
                      if (depth == 0) {
                        scale = animating ? 1 - 0.07 * out : 1.0;
                        dy = animating ? -8 * out : 0.0;
                        darkness = 0.0;
                        tx = out * (cardW * 1.15) + drag * cardW * 0.42;
                        rot = out * 0.14 + drag * 0.09;
                        opacity = 1 - 0.15 * out;
                      } else {
                        final eff = animating
                            ? (depth - rise).clamp(0.0, 4.0)
                            : depth.toDouble();
                        scale = 1 - 0.06 * eff;
                        dy = 12 * eff;
                        darkness = (0.32 * eff).clamp(0.0, 0.5);
                      }
                      final card = cardWidgets[depth];
                      final shaded = darkness > 0.001
                          ? SizedBox(
                              width: cardW,
                              height: cardH,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  card,
                                  IgnorePointer(
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: Colors.black
                                            .withOpacity(darkness),
                                        borderRadius:
                                            BorderRadius.circular(22),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : card;
                      children.add(
                        Transform.translate(
                          offset: Offset(tx, dy),
                          child: Transform.rotate(
                            angle: rot,
                            child: Transform.scale(
                              scale: scale,
                              child: Opacity(
                                opacity: opacity.clamp(0.0, 1.0),
                                child: shaded,
                              ),
                            ),
                          ),
                        ),
                      );
                    }
                    return Stack(
                      alignment: Alignment.center,
                      clipBehavior: Clip.none,
                      children: children,
                    );
                  },
                );
              },
            ),
          ),
        ),
        const SizedBox(height: 8),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 320),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, anim) {
            return FadeTransition(
              opacity: anim,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, -0.12),
                  end: Offset.zero,
                ).animate(anim),
                child: child,
              ),
            );
          },
          child: Container(
            key: ValueKey('dir_desc_${activeDir.key}'),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: const Color(0xFF1C1815),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.white.withOpacity(0.06)),
            ),
            child: Text(
              activeDir.annotation,
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: Color(0xFFCFC5BA),
              ),
            ),
          ),
        ),
        Row(
          children: [
            for (var i = 0; i < n; i++)
              AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                margin: const EdgeInsets.only(right: 5),
                width: i == active ? 18 : 7,
                height: 7,
                decoration: BoxDecoration(
                  color: i == active
                      ? dirs[i].accent
                      : Colors.white.withOpacity(0.22),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            const Spacer(),
            TextButton.icon(
              onPressed: canShuffle && !_animating ? _shuffle : null,
              icon: const Icon(Icons.shuffle_rounded, size: 16),
              label: const Text('Перемешать'),
            ),
            TextButton.icon(
              onPressed: widget.onOpen,
              icon: const Icon(Icons.grid_view_rounded, size: 16),
              label: const Text('Открыть'),
            ),
          ],
        ),
      ],
    );
  }
}

class _DirectionCard extends StatelessWidget {
  final _LibraryDirection direction;
  final double width;
  final double height;
  final double darkness;
  final Widget Function(Book book) coverBuilder;

  const _DirectionCard({
    required this.direction,
    required this.width,
    required this.height,
    required this.darkness,
    required this.coverBuilder,
  });

  @override
  Widget build(BuildContext context) {
    final d = direction;
    final covers = d.books.take(3).toList();
    final countLabel =
        '${d.books.length} ${LibraryScreenFormat.pluralBooks(d.books.length)}';
    return SizedBox(
      width: width,
      height: height,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: d.gradient,
          ),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: d.accent.withOpacity(0.35)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.45),
              blurRadius: 20,
              offset: const Offset(0, 9),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                right: -36,
                top: -36,
                child: Container(
                  width: 150,
                  height: 150,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: d.accent.withOpacity(0.10),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 12, 14),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.all(6),
                                decoration: BoxDecoration(
                                  color: d.accent.withOpacity(0.16),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  d.icon,
                                  size: 16,
                                  color: d.accent,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.black.withOpacity(0.28),
                                  borderRadius: BorderRadius.circular(99),
                                ),
                                child: Text(
                                  countLabel,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: d.accent,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const Spacer(),
                          Text(
                            d.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w800,
                              height: 1.15,
                              color: Color(0xFFF3ECE4),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            d.subtitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11.5,
                              height: 1.2,
                              color: Color(0xFFA89E93),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 108,
                      child: covers.isEmpty
                          ? Center(
                              child: Icon(
                                d.icon,
                                size: 40,
                                color: d.accent.withOpacity(0.6),
                              ),
                            )
                          : Stack(
                              clipBehavior: Clip.none,
                              children: [
                                for (var i = 0; i < covers.length; i++)
                                  Positioned(
                                    left: 2.0 + i * 24,
                                    top: 26.0 - (i == 1 ? 8 : 0),
                                    child: Transform.rotate(
                                      angle: (i - (covers.length - 1) / 2) *
                                          0.13,
                                      child: SizedBox(
                                        width: 64,
                                        height: 92,
                                        child: coverBuilder(covers[i]),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
              if (darkness > 0.001)
                IgnorePointer(
                  child: ColoredBox(
                    color: Colors.black.withOpacity(darkness),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Небольшой помощник для подписи количества книг на карточке.
class LibraryScreenFormat {
  static String pluralBooks(int n) {
    final m10 = n.abs() % 10;
    final m100 = n.abs() % 100;
    if (m10 == 1 && m100 != 11) return 'книга';
    if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return 'книги';
    return 'книг';
  }
}
