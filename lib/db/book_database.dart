import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import '../models/book_models.dart';
import '../models/comic_models.dart';

class SearchHit {
  final int chapterIndex;
  final String chapterTitle;
  final int orderIndex;
  final String snippet;

  const SearchHit({
    required this.chapterIndex,
    required this.chapterTitle,
    required this.orderIndex,
    required this.snippet,
  });
}

class BookDatabase {
  static final BookDatabase instance = BookDatabase._();
  BookDatabase._();

  Database? _db;

  Future<String> getDatabaseFilePath() async {
    final dbPath = await getDatabasesPath();
    return join(dbPath, 'transreader_books.db');
  }

  Future<void> _ensureSchemaUpToDate(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS dictionary (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        sourceText TEXT NOT NULL,
        translatedText TEXT NOT NULL,
        bookTitle TEXT NOT NULL DEFAULT '',
        createdAt INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS bookmarks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        bookId TEXT NOT NULL,
        chapterIndex INTEGER NOT NULL DEFAULT 0,
        chapterTitle TEXT NOT NULL DEFAULT '',
        pageIndex INTEGER NOT NULL DEFAULT 0,
        paragraphOrder INTEGER NOT NULL DEFAULT -1,
        quoteText TEXT NOT NULL,
        noteText TEXT NOT NULL DEFAULT '',
        colorHex INTEGER NOT NULL DEFAULT 4294956367,
        createdAt INTEGER NOT NULL DEFAULT 0,
        syncId TEXT NOT NULL DEFAULT '',
        updatedAt INTEGER NOT NULL DEFAULT 0
      )
    ''');

    final bmColumns = await db.rawQuery('PRAGMA table_info(bookmarks)');
    final bmColNames = bmColumns.map((c) => c['name'].toString()).toSet();
    if (!bmColNames.contains('paragraphOrder')) {
      await db.execute(
        'ALTER TABLE bookmarks ADD COLUMN paragraphOrder INTEGER NOT NULL DEFAULT -1',
      );
    }
    if (!bmColNames.contains('syncId')) {
      await db.execute(
        'ALTER TABLE bookmarks ADD COLUMN syncId TEXT NOT NULL DEFAULT ""',
      );
    }
    if (!bmColNames.contains('updatedAt')) {
      await db.execute(
        'ALTER TABLE bookmarks ADD COLUMN updatedAt INTEGER NOT NULL DEFAULT 0',
      );
    }
    await db.execute(
      'UPDATE bookmarks SET syncId = "legacy-" || id WHERE syncId IS NULL OR syncId = ""',
    );
    await db.execute(
      'UPDATE bookmarks SET updatedAt = createdAt WHERE updatedAt = 0',
    );

    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_dirty (
        collection TEXT NOT NULL,
        itemId TEXT NOT NULL,
        updatedAt INTEGER NOT NULL,
        deleted INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (collection, itemId)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_meta (
        itemKey TEXT PRIMARY KEY,
        updatedAt INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_state (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL DEFAULT ''
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_files (
        fileKey TEXT PRIMARY KEY,
        bookId TEXT NOT NULL DEFAULT '',
        updatedAt INTEGER NOT NULL DEFAULT 0,
        deleted INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_files_remote (
        fileKey TEXT PRIMARY KEY,
        updatedAt INTEGER NOT NULL DEFAULT 0
      )
    ''');

    final bookColumns = await db.rawQuery('PRAGMA table_info(books)');
    final bookColNames = bookColumns.map((c) => c['name'].toString()).toSet();

    if (!bookColNames.contains('author')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN author TEXT NOT NULL DEFAULT ""',
      );
    }
    if (!bookColNames.contains('coverBase64')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN coverBase64 TEXT',
      );
    }
    if (!bookColNames.contains('lastChapterIndex')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN lastChapterIndex INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!bookColNames.contains('lastPageIndex')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN lastPageIndex INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!bookColNames.contains('lastScrollOffset')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN lastScrollOffset REAL NOT NULL DEFAULT 0.0',
      );
    }
    if (!bookColNames.contains('lastParagraphOrder')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN lastParagraphOrder INTEGER NOT NULL DEFAULT -1',
      );
    }
    if (!bookColNames.contains('lastParagraphFraction')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN lastParagraphFraction REAL NOT NULL DEFAULT 0.0',
      );
    }
    if (!bookColNames.contains('series')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN series TEXT NOT NULL DEFAULT ""',
      );
    }
    if (!bookColNames.contains('seriesIndex')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN seriesIndex INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!bookColNames.contains('lastReadAt')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN lastReadAt INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!bookColNames.contains('coverPath')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN coverPath TEXT NOT NULL DEFAULT ""',
      );
    }
    if (!bookColNames.contains('totalPages')) {
      await db.execute(
        'ALTER TABLE books ADD COLUMN totalPages INTEGER NOT NULL DEFAULT 0',
      );
    }

    await db.execute('''
      CREATE TABLE IF NOT EXISTS comic_pages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        bookId TEXT NOT NULL,
        chapterIndex INTEGER NOT NULL DEFAULT 0,
        pageIndex INTEGER NOT NULL DEFAULT 0,
        imagePath TEXT NOT NULL,
        width INTEGER NOT NULL DEFAULT 0,
        height INTEGER NOT NULL DEFAULT 0,
        regionsJson TEXT NOT NULL DEFAULT '',
        updatedAt INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_comic_pages_book ON comic_pages (bookId, pageIndex)',
    );

    await db.execute('''
      CREATE TABLE IF NOT EXISTS comic_translation_queue (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        bookId TEXT NOT NULL,
        pageId INTEGER NOT NULL,
        pageIndex INTEGER NOT NULL DEFAULT 0,
        chapterIndex INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'pending',
        error TEXT NOT NULL DEFAULT '',
        attempts INTEGER NOT NULL DEFAULT 0,
        targetLanguage TEXT NOT NULL DEFAULT 'Russian',
        ocrScript TEXT NOT NULL DEFAULT '',
        label TEXT NOT NULL DEFAULT '',
        createdAt INTEGER NOT NULL DEFAULT 0,
        updatedAt INTEGER NOT NULL DEFAULT 0,
        UNIQUE(bookId, pageId)
      )
    ''');

    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_comic_queue_book ON comic_translation_queue (bookId, chapterIndex, pageIndex)',
    );

    await db.execute('''
      CREATE TABLE IF NOT EXISTS reading_daily (
        dateKey TEXT PRIMARY KEY,
        seconds INTEGER NOT NULL DEFAULT 0,
        pages INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS book_reading_stats (
        bookId TEXT PRIMARY KEY,
        seconds INTEGER NOT NULL DEFAULT 0,
        pages INTEGER NOT NULL DEFAULT 0,
        lastReadAt INTEGER NOT NULL DEFAULT 0
      )
    ''');

    final paraColumns = await db.rawQuery('PRAGMA table_info(paragraphs)');
    final paraColNames = paraColumns.map((c) => c['name'].toString()).toSet();

    if (!paraColNames.contains('wordAlignJson')) {
      await db.execute(
        'ALTER TABLE paragraphs ADD COLUMN wordAlignJson TEXT',
      );
    }
  }

  Future<Database> get database async {
    if (_db != null && _db!.isOpen) return _db!;
    final path = await getDatabaseFilePath();
    _db = await openDatabase(
      path,
      version: 11,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE books (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            author TEXT NOT NULL DEFAULT '',
            format TEXT NOT NULL,
            coverBase64 TEXT,
            totalChapters INTEGER NOT NULL,
            lastChapterIndex INTEGER NOT NULL DEFAULT 0,
            lastPageIndex INTEGER NOT NULL DEFAULT 0,
            lastScrollOffset REAL NOT NULL DEFAULT 0.0,
            lastParagraphOrder INTEGER NOT NULL DEFAULT -1,
            lastParagraphFraction REAL NOT NULL DEFAULT 0.0,
            series TEXT NOT NULL DEFAULT '',
            seriesIndex INTEGER NOT NULL DEFAULT 0,
            lastReadAt INTEGER NOT NULL DEFAULT 0,
            coverPath TEXT NOT NULL DEFAULT '',
            totalPages INTEGER NOT NULL DEFAULT 0
          )
        ''');

        await db.execute('''
          CREATE TABLE chapters (
            bookId TEXT NOT NULL,
            chapterIndex INTEGER NOT NULL,
            title TEXT NOT NULL,
            status INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (bookId, chapterIndex)
          )
        ''');

        await db.execute('''
          CREATE TABLE paragraphs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            bookId TEXT NOT NULL,
            chapterIndex INTEGER NOT NULL,
            orderIndex INTEGER NOT NULL,
            sourceText TEXT NOT NULL,
            translatedText TEXT,
            wordAlignJson TEXT
          )
        ''');

        await db.execute(
          'CREATE INDEX idx_paragraphs_book_ch ON paragraphs (bookId, chapterIndex, orderIndex)',
        );

        await _ensureSchemaUpToDate(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        await _ensureSchemaUpToDate(db);
      },
      onOpen: (db) async {
        await _ensureSchemaUpToDate(db);
      },
    );
    return _db!;
  }

  Future<String?> exportBackup() async {
    final db = await database;
    await db.rawQuery('PRAGMA wal_checkpoint(FULL)');

    final sourcePath = await getDatabaseFilePath();
    final sourceFile = File(sourcePath);
    if (!await sourceFile.exists()) {
      throw Exception('Файл библиотеки ещё не создан');
    }

    final bytes = await sourceFile.readAsBytes();
    final now = DateTime.now();
    final stamp =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';

    final savedPath = await FilePicker.platform.saveFile(
      dialogTitle: 'Сохранить резервную копию книг и словаря',
      fileName: 'TransReader_backup_$stamp.db',
      bytes: bytes,
    );

    return savedPath;
  }

  Future<bool> importBackup() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
      withData: true,
    );
    if (result == null || result.files.isEmpty) return false;

    final file = result.files.first;
    final bytes = file.bytes ??
        (file.path != null ? await File(file.path!).readAsBytes() : null);

    if (bytes == null || bytes.length < 16) {
      throw Exception('Выбран пустой или повреждённый файл');
    }

    final header = String.fromCharCodes(bytes.take(15));
    if (header != 'SQLite format 3') {
      throw Exception('Этот файл не является резервной копией TransReader (.db)');
    }

    if (_db != null && _db!.isOpen) {
      await _db!.close();
      _db = null;
    }

    final targetPath = await getDatabaseFilePath();
    for (final suffix in ['', '-wal', '-shm', '-journal']) {
      final f = File('$targetPath$suffix');
      if (await f.exists()) {
        await f.delete();
      }
    }

    await File(targetPath).writeAsBytes(bytes, flush: true);
    await database;
    return true;
  }

  Future<void> insertBookWithChapters(
    Book book,
    List<Chapter> chapters,
    List<ParagraphItem> paragraphs,
  ) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert('books', book.toMap());
      for (final ch in chapters) {
        await txn.insert('chapters', ch.toMap());
      }
      final batch = txn.batch();
      for (final p in paragraphs) {
        batch.insert('paragraphs', p.toMap());
      }
      await batch.commit(noResult: true);
    });
    await _markDirty('books', book.id);
    await _markDirty('book_content', book.id);
    createAutoBackup();
  }

  Future<List<Book>> getBooks() async {
    final db = await database;
    final rows = await db.query(
      'books',
      orderBy: 'lastReadAt DESC, rowid DESC',
    );
    return rows.map((e) => Book.fromMap(e)).toList();
  }

  Future<Book?> getBookById(String bookId) async {
    final db = await database;
    final rows = await db.query(
      'books',
      where: 'id = ?',
      whereArgs: [bookId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Book.fromMap(rows.first);
  }

  Future<void> updateBookReadingProgress({
    required String bookId,
    required int chapterIndex,
    required int pageIndex,
    required double scrollOffset,
    int? paragraphOrder,
    double? paragraphFraction,
  }) async {
    final db = await database;
    await db.update(
      'books',
      {
        'lastChapterIndex': chapterIndex,
        'lastPageIndex': pageIndex,
        'lastScrollOffset': scrollOffset,
        if (paragraphOrder != null) 'lastParagraphOrder': paragraphOrder,
        if (paragraphFraction != null)
          'lastParagraphFraction': paragraphFraction,
        'lastReadAt': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [bookId],
    );
    await _markDirty('books', bookId);
    // Периодически обновляем локальную резервную копию (не чаще раза в минуту).
    createAutoBackup();
  }

  Future<void> updateBookMetadata({
    required String bookId,
    required String title,
    required String author,
    required String series,
    required int seriesIndex,
  }) async {
    final db = await database;
    await db.update(
      'books',
      {
        'title': title.trim(),
        'author': author.trim(),
        'series': series.trim(),
        'seriesIndex': seriesIndex < 0 ? 0 : seriesIndex,
      },
      where: 'id = ?',
      whereArgs: [bookId],
    );
    await _markDirty('books', bookId);
    createAutoBackup();
  }

  // ---------------------------------------------------------------------------
  // Статистика чтения
  // ---------------------------------------------------------------------------

  static String dateKeyFor(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  Future<void> addReadingActivity({
    required String bookId,
    required int seconds,
    int pages = 0,
  }) async {
    final safeSeconds = seconds < 0 ? 0 : seconds;
    final safePages = pages < 0 ? 0 : pages;
    if (safeSeconds == 0 && safePages == 0) return;
    final db = await database;
    final today = dateKeyFor(DateTime.now());
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      final existingDaily = await txn.query(
        'reading_daily',
        where: 'dateKey = ?',
        whereArgs: [today],
        limit: 1,
      );
      if (existingDaily.isEmpty) {
        await txn.insert('reading_daily', {
          'dateKey': today,
          'seconds': safeSeconds,
          'pages': safePages,
        });
      } else {
        await txn.update(
          'reading_daily',
          {
            'seconds': ((existingDaily.first['seconds'] as int?) ?? 0) +
                safeSeconds,
            'pages':
                ((existingDaily.first['pages'] as int?) ?? 0) + safePages,
          },
          where: 'dateKey = ?',
          whereArgs: [today],
        );
      }

      final existingBook = await txn.query(
        'book_reading_stats',
        where: 'bookId = ?',
        whereArgs: [bookId],
        limit: 1,
      );
      if (existingBook.isEmpty) {
        await txn.insert('book_reading_stats', {
          'bookId': bookId,
          'seconds': safeSeconds,
          'pages': safePages,
          'lastReadAt': now,
        });
      } else {
        await txn.update(
          'book_reading_stats',
          {
            'seconds': ((existingBook.first['seconds'] as int?) ?? 0) +
                safeSeconds,
            'pages': ((existingBook.first['pages'] as int?) ?? 0) + safePages,
            'lastReadAt': now,
          },
          where: 'bookId = ?',
          whereArgs: [bookId],
        );
      }
    });
  }

  Future<Map<String, DailyReadingStat>> getReadingDailyMap() async {
    final db = await database;
    final rows = await db.query('reading_daily');
    final map = <String, DailyReadingStat>{};
    for (final r in rows) {
      final key = (r['dateKey'] as String?) ?? '';
      if (key.isEmpty) continue;
      map[key] = DailyReadingStat(
        dateKey: key,
        seconds: (r['seconds'] as int?) ?? 0,
        pages: (r['pages'] as int?) ?? 0,
      );
    }
    return map;
  }

  Future<List<BookReadingStat>> getBookReadingStats() async {
    final db = await database;
    final rows = await db.query(
      'book_reading_stats',
      orderBy: 'seconds DESC',
    );
    return rows
        .map(
          (r) => BookReadingStat(
            bookId: (r['bookId'] as String?) ?? '',
            seconds: (r['seconds'] as int?) ?? 0,
            pages: (r['pages'] as int?) ?? 0,
            lastReadAt: (r['lastReadAt'] as int?) ?? 0,
          ),
        )
        .where((s) => s.bookId.isNotEmpty)
        .toList();
  }

  Future<DailyReadingStat> getTodayReadingStat() async {
    final db = await database;
    final today = dateKeyFor(DateTime.now());
    final rows = await db.query(
      'reading_daily',
      where: 'dateKey = ?',
      whereArgs: [today],
      limit: 1,
    );
    if (rows.isEmpty) return DailyReadingStat(dateKey: today);
    return DailyReadingStat(
      dateKey: today,
      seconds: (rows.first['seconds'] as int?) ?? 0,
      pages: (rows.first['pages'] as int?) ?? 0,
    );
  }

  // ---------------------------------------------------------------------------
  // Автоматические локальные резервные копии (переживают обновление приложения)
  // ---------------------------------------------------------------------------

  DateTime? _lastAutoBackup;
  bool _autoBackupRunning = false;

  Future<File> _autoBackupFile() async {
    final dir = await getApplicationDocumentsDirectory();
    final backupDir = Directory(join(dir.path, 'autobackup'));
    if (!await backupDir.exists()) {
      await backupDir.create(recursive: true);
    }
    return File(join(backupDir.path, 'transreader_auto.db'));
  }

  Future<void> createAutoBackup({bool force = false}) async {
    if (_autoBackupRunning) return;
    final now = DateTime.now();
    if (!force &&
        _lastAutoBackup != null &&
        now.difference(_lastAutoBackup!) < const Duration(seconds: 60)) {
      return;
    }
    _autoBackupRunning = true;
    try {
      final db = await database;
      await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
      final source = File(await getDatabaseFilePath());
      if (!await source.exists()) return;
      final target = await _autoBackupFile();
      final tmp = File('${target.path}.tmp');
      await source.copy(tmp.path);
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
      _lastAutoBackup = now;
    } catch (_) {
      // Резервная копия не должна ломать сохранение прогресса.
    } finally {
      _autoBackupRunning = false;
    }
  }

  /// Если основная база пуста, а автоматическая копия есть — восстанавливает её.
  Future<bool> restoreAutoBackupIfEmpty() async {
    try {
      final db = await database;
      final count = Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT(*) FROM books'),
          ) ??
          0;
      if (count > 0) return false;

      final backup = await _autoBackupFile();
      if (!await backup.exists()) return false;
      final bytes = await backup.readAsBytes();
      if (bytes.length < 16) return false;
      final header = String.fromCharCodes(bytes.take(15));
      if (header != 'SQLite format 3') return false;

      if (_db != null && _db!.isOpen) {
        await _db!.close();
        _db = null;
      }
      final targetPath = await getDatabaseFilePath();
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final f = File('$targetPath$suffix');
        if (await f.exists()) {
          await f.delete();
        }
      }
      await File(targetPath).writeAsBytes(bytes, flush: true);
      final reopened = await database;
      final restoredCount = Sqflite.firstIntValue(
            await reopened.rawQuery('SELECT COUNT(*) FROM books'),
          ) ??
          0;
      return restoredCount > 0;
    } catch (_) {
      return false;
    }
  }

  Future<List<ComicPage>> getComicPages(String bookId) async {
    final db = await database;
    final rows = await db.query(
      'comic_pages',
      where: 'bookId = ?',
      whereArgs: [bookId],
      orderBy: 'pageIndex ASC',
    );
    return rows.map((e) => ComicPage.fromMap(e)).toList();
  }

  Future<void> updateComicPageRegions({
    required int pageId,
    required String regionsJson,
  }) async {
    final db = await database;
    await db.update(
      'comic_pages',
      {
        'regionsJson': regionsJson,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [pageId],
    );
    final rows = await db.query(
      'comic_pages',
      columns: ['bookId', 'pageIndex'],
      where: 'id = ?',
      whereArgs: [pageId],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final bookId = rows.first['bookId']?.toString() ?? '';
      final pageIndex = rows.first['pageIndex']?.toString() ?? '';
      if (bookId.isNotEmpty) {
        await _markDirty('comic_pages', '$bookId:$pageIndex');
      }
    }
  }

  Future<ComicPage?> getComicPageById(int pageId) async {
    final db = await database;
    final rows = await db.query(
      'comic_pages',
      where: 'id = ?',
      whereArgs: [pageId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return ComicPage.fromMap(rows.first);
  }

  // ---------------------------------------------------------------------------
  // Постоянная очередь перевода комиксов
  // ---------------------------------------------------------------------------

  /// Добавляет страницы в очередь. Уже переведённые, а также страницы,
  /// которые уже стоят в очереди (кроме ошибочных), пропускаются.
  Future<int> enqueueComicTranslation({
    required String bookId,
    required List<int> pageIndices,
    required String targetLanguage,
    required String ocrScript,
    String label = '',
  }) async {
    if (pageIndices.isEmpty) return 0;
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final pages = await getComicPages(bookId);
    final byIndex = {for (final p in pages) p.pageIndex: p};
    final existingRows = await db.query(
      'comic_translation_queue',
      where: 'bookId = ?',
      whereArgs: [bookId],
    );
    final existingByPageId = <int, Map<String, dynamic>>{};
    for (final row in existingRows) {
      final pid = row['pageId'];
      if (pid is int) existingByPageId[pid] = row;
    }
    final batch = db.batch();
    int queued = 0;
    for (final idx in pageIndices.toSet()) {
      final page = byIndex[idx];
      if (page == null || page.id == null || page.isTranslated) continue;
      final existing = existingByPageId[page.id!];
      if (existing != null && existing['status'] != 'error') continue;
      batch.insert(
        'comic_translation_queue',
        {
          'bookId': bookId,
          'pageId': page.id,
          'pageIndex': page.pageIndex,
          'chapterIndex': page.chapterIndex,
          'status': 'pending',
          'error': '',
          'attempts': 0,
          'targetLanguage': targetLanguage,
          'ocrScript': ocrScript,
          'label': label,
          'createdAt': now,
          'updatedAt': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      queued++;
    }
    if (queued > 0) {
      await batch.commit(noResult: true);
    }
    return queued;
  }

  Future<List<ComicQueueJob>> getComicQueueJobs({String? bookId}) async {
    final db = await database;
    final rows = await db.query(
      'comic_translation_queue',
      where: bookId == null ? null : 'bookId = ?',
      whereArgs: bookId == null ? null : [bookId],
      orderBy: 'chapterIndex ASC, pageIndex ASC, id ASC',
    );
    return rows.map((e) => ComicQueueJob.fromMap(e)).toList();
  }

  /// Следующее задание очереди: сначала pending, а если их нет — ошибочные
  /// с наименьшим числом попыток (чтобы «продолжить» могло дожать упавшие).
  Future<ComicQueueJob?> getNextComicQueueJob() async {
    final db = await database;
    final rows = await db.query(
      'comic_translation_queue',
      where: "status = 'pending'",
      orderBy: 'chapterIndex ASC, pageIndex ASC, id ASC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return ComicQueueJob.fromMap(rows.first);
  }

  Future<void> updateComicQueueJob(
    int id, {
    String? status,
    String? error,
    int? attempts,
  }) async {
    final db = await database;
    final values = <String, Object?>{
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    };
    if (status != null) values['status'] = status;
    if (error != null) values['error'] = error;
    if (attempts != null) values['attempts'] = attempts;
    await db.update(
      'comic_translation_queue',
      values,
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> deleteComicQueueJob(int id) async {
    final db = await database;
    await db.delete(
      'comic_translation_queue',
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Удаляет из очереди страницы книги. Активное (`running`) задание
  /// не трогаем — оно завершится само, если [includeRunning] = false.
  Future<int> clearComicQueue(String bookId, {bool includeErrors = true}) async {
    final db = await database;
    final where = includeErrors
        ? "bookId = ? AND status IN ('pending', 'error')"
        : "bookId = ? AND status = 'pending'";
    return db.delete(
      'comic_translation_queue',
      where: where,
      whereArgs: [bookId],
    );
  }

  Future<int> requeueErroredComicJobs(String bookId) async {
    final db = await database;
    return db.update(
      'comic_translation_queue',
      {
        'status': 'pending',
        'error': '',
        'attempts': 0,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
      where: "bookId = ? AND status = 'error'",
      whereArgs: [bookId],
    );
  }

  /// После аварийного завершения приложения возвращает зависшие задания
  /// в очередь.
  Future<void> resetRunningComicJobs() async {
    final db = await database;
    await db.update(
      'comic_translation_queue',
      {
        'status': 'pending',
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
      where: "status = 'running'",
    );
  }

  /// Синхронизирует статус главы комикса с фактическим количеством
  /// переведённых страниц.
  Future<void> refreshComicChapterStatus(
    String bookId,
    int chapterIndex,
  ) async {
    final db = await database;
    final rows = await db.query(
      'comic_pages',
      columns: ['regionsJson'],
      where: 'bookId = ? AND chapterIndex = ?',
      whereArgs: [bookId, chapterIndex],
    );
    if (rows.isEmpty) return;
    int translated = 0;
    for (final row in rows) {
      final regions =
          ComicTextRegion.decodeList((row['regionsJson'] as String?) ?? '');
      if (regions.any((r) => r.hasTranslation)) translated++;
    }
    final ChapterStatus status;
    if (translated == 0) {
      status = ChapterStatus.pending;
    } else if (translated == rows.length) {
      status = ChapterStatus.completed;
    } else {
      status = ChapterStatus.partial;
    }
    await updateChapterStatus(bookId, chapterIndex, status);
  }

  Future<void> insertComicWithPages(
    Book book,
    List<Chapter> chapters,
    List<ComicPage> pages,
  ) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert('books', book.toMap());
      for (final ch in chapters) {
        await txn.insert('chapters', ch.toMap());
      }
      final batch = txn.batch();
      for (final p in pages) {
        batch.insert('comic_pages', p.toMap());
      }
      await batch.commit(noResult: true);
    });
    await _markDirty('books', book.id);
    await _markDirty('book_content', book.id);
    // Регистрируем картинки страниц для файловой синхронизации.
    for (final p in pages) {
      final rel = await relativeDocsPath(p.imagePath);
      if (rel != null) {
        await registerSyncFile(rel, bookId: book.id);
      }
    }
    createAutoBackup();
  }

  Future<List<Chapter>> getChapters(String bookId) async {
    final db = await database;
    final rows = await db.query(
      'chapters',
      where: 'bookId = ?',
      whereArgs: [bookId],
      orderBy: 'chapterIndex ASC',
    );
    return rows.map((e) => Chapter.fromMap(e)).toList();
  }

  Future<List<ParagraphItem>> getChapterParagraphs(
    String bookId,
    int chapterIndex,
  ) async {
    final db = await database;
    final rows = await db.query(
      'paragraphs',
      where: 'bookId = ? AND chapterIndex = ?',
      whereArgs: [bookId, chapterIndex],
      orderBy: 'orderIndex ASC',
    );
    return rows.map((e) => ParagraphItem.fromMap(e)).toList();
  }

  Future<List<SearchHit>> searchInBook(String bookId, String query) async {
    final clean = query.trim();
    if (clean.length < 2) return [];
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT p.chapterIndex, c.title AS chapterTitle, p.orderIndex, p.sourceText, p.translatedText
      FROM paragraphs p
      LEFT JOIN chapters c ON c.bookId = p.bookId AND c.chapterIndex = p.chapterIndex
      WHERE p.bookId = ? AND (p.sourceText LIKE ? OR p.translatedText LIKE ?)
      ORDER BY p.chapterIndex ASC, p.orderIndex ASC
      LIMIT 60
    ''', [bookId, '%$clean%', '%$clean%']);

    final lowerQ = clean.toLowerCase();
    return rows.map((r) {
      final tr = (r['translatedText'] as String?) ?? '';
      final src = (r['sourceText'] as String?) ?? '';
      final chosen = tr.toLowerCase().contains(lowerQ) ? tr : src;
      return SearchHit(
        chapterIndex: (r['chapterIndex'] as int?) ?? 0,
        chapterTitle: (r['chapterTitle'] as String?) ?? 'Глава',
        orderIndex: (r['orderIndex'] as int?) ?? 0,
        snippet: chosen,
      );
    }).toList();
  }

  Future<void> updateParagraphTranslation(
    int paragraphId,
    String translatedText, {
    Map<String, String> wordAlignMap = const {},
  }) async {
    final db = await database;
    await db.update(
      'paragraphs',
      {
        'translatedText': translatedText,
        'wordAlignJson': wordAlignMap.isEmpty ? null : jsonEncode(wordAlignMap),
      },
      where: 'id = ?',
      whereArgs: [paragraphId],
    );
    final rows = await db.query(
      'paragraphs',
      columns: ['bookId'],
      where: 'id = ?',
      whereArgs: [paragraphId],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final bookId = rows.first['bookId']?.toString() ?? '';
      if (bookId.isNotEmpty) {
        await _markDirty('book_content', bookId);
      }
    }
  }

  Future<void> updateChapterStatus(
    String bookId,
    int chapterIndex,
    ChapterStatus status,
  ) async {
    final db = await database;
    await db.update(
      'chapters',
      {'status': status.index},
      where: 'bookId = ? AND chapterIndex = ?',
      whereArgs: [bookId, chapterIndex],
    );
    await _markDirty('book_content', bookId);
  }

  Future<void> clearTranslationsForChapters(
    String bookId,
    List<int> chapterIndices,
  ) async {
    if (chapterIndices.isEmpty) return;
    final db = await database;
    await db.transaction((txn) async {
      for (final chIdx in chapterIndices) {
        await txn.update(
          'paragraphs',
          {'translatedText': null, 'wordAlignJson': null},
          where: 'bookId = ? AND chapterIndex = ?',
          whereArgs: [bookId, chIdx],
        );
        await txn.update(
          'chapters',
          {'status': ChapterStatus.pending.index},
          where: 'bookId = ? AND chapterIndex = ?',
          whereArgs: [bookId, chIdx],
        );
      }
    });
    await _markDirty('book_content', bookId);
  }

  Future<void> deleteBook(String bookId) async {
    final db = await database;
    final bookmarkRows = await db.query(
      'bookmarks',
      columns: ['syncId'],
      where: 'bookId = ?',
      whereArgs: [bookId],
    );
    for (final row in bookmarkRows) {
      final syncId = row['syncId']?.toString() ?? '';
      if (syncId.isNotEmpty) {
        await _markDirty('bookmarks', syncId, deleted: true);
      }
    }
    await _markDirty('books', bookId, deleted: true);
    await _markDirty('book_content', bookId, deleted: true);
    // Удаляем и файлы книги (страницы комикса, оригинал) с сервера.
    final fileRows = await db.query(
      'sync_files',
      columns: ['fileKey'],
      where: 'bookId = ?',
      whereArgs: [bookId],
    );
    for (final row in fileRows) {
      final key = row['fileKey']?.toString() ?? '';
      if (key.isNotEmpty) {
        await markSyncFileDeleted(key);
      }
    }
    await _deleteBookInternal(bookId);
    createAutoBackup();
  }

  Future<void> _deleteBookInternal(String bookId) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('bookmarks', where: 'bookId = ?', whereArgs: [bookId]);
      await txn.delete('paragraphs', where: 'bookId = ?', whereArgs: [bookId]);
      await txn.delete('chapters', where: 'bookId = ?', whereArgs: [bookId]);
      await txn.delete('comic_pages', where: 'bookId = ?', whereArgs: [bookId]);
      await txn.delete(
        'comic_translation_queue',
        where: 'bookId = ?',
        whereArgs: [bookId],
      );
      await txn.delete('books', where: 'id = ?', whereArgs: [bookId]);
      await txn.delete(
        'book_reading_stats',
        where: 'bookId = ?',
        whereArgs: [bookId],
      );
    });
    // Удаляем распакованные страницы комикса с диска.
    try {
      final docs = await getApplicationDocumentsDirectory();
      final comicDir = Directory(join(docs.path, 'comics', bookId));
      if (await comicDir.exists()) {
        await comicDir.delete(recursive: true);
      }
    } catch (_) {}
  }

  String _generateSyncId() {
    final rand = math.Random();
    final now = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final rnd = rand.nextInt(0x7fffffff).toRadixString(36);
    return 'tr-$now-$rnd';
  }

  Future<int> addBookmark(BookBookmark bookmark) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final toSave = bookmark.copyWith(
      syncId: bookmark.syncId.isEmpty ? _generateSyncId() : bookmark.syncId,
      updatedAt: bookmark.updatedAt > 0 ? bookmark.updatedAt : now,
    );
    final id = await db.insert('bookmarks', toSave.toMap());
    await _markDirty('bookmarks', toSave.syncId, timestamp: toSave.updatedAt);
    return id;
  }

  Future<void> updateBookmark(BookBookmark bookmark) async {
    if (bookmark.id == null) return;
    final db = await database;
    final existingRows = await db.query(
      'bookmarks',
      columns: ['syncId'],
      where: 'id = ?',
      whereArgs: [bookmark.id],
      limit: 1,
    );
    final syncId = bookmark.syncId.isNotEmpty
        ? bookmark.syncId
        : (existingRows.isNotEmpty
            ? (existingRows.first['syncId']?.toString() ?? '')
            : _generateSyncId());
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'bookmarks',
      {
        'quoteText': bookmark.quoteText,
        'noteText': bookmark.noteText,
        'colorHex': bookmark.colorHex,
        'pageIndex': bookmark.pageIndex,
        'paragraphOrder': bookmark.paragraphOrder,
        'chapterIndex': bookmark.chapterIndex,
        'chapterTitle': bookmark.chapterTitle,
        'syncId': syncId,
        'updatedAt': now,
      },
      where: 'id = ?',
      whereArgs: [bookmark.id],
    );
    if (syncId.isNotEmpty) {
      await _markDirty('bookmarks', syncId, timestamp: now);
    }
  }

  Future<List<BookBookmark>> getBookmarksForBook(String bookId) async {
    final db = await database;
    final rows = await db.query(
      'bookmarks',
      where: 'bookId = ?',
      whereArgs: [bookId],
      orderBy:
          'chapterIndex ASC, paragraphOrder ASC, pageIndex ASC, id DESC',
    );
    return rows.map((e) => BookBookmark.fromMap(e)).toList();
  }

  Future<void> deleteBookmark(int id) async {
    final db = await database;
    final rows = await db.query(
      'bookmarks',
      columns: ['syncId'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    await db.delete('bookmarks', where: 'id = ?', whereArgs: [id]);
    if (rows.isNotEmpty) {
      final syncId = rows.first['syncId']?.toString() ?? '';
      if (syncId.isNotEmpty) {
        await _markDirty('bookmarks', syncId, deleted: true);
      }
    }
  }

  Future<void> addDictionaryEntry(DictionaryEntry entry) async {
    final db = await database;
    final cleanSource = entry.sourceText.trim();
    if (cleanSource.isEmpty) return;

    final existing = await db.query(
      'dictionary',
      where: 'LOWER(sourceText) = LOWER(?)',
      whereArgs: [cleanSource],
    );

    if (existing.isNotEmpty) {
      await db.update(
        'dictionary',
        {
          'translatedText': entry.translatedText.trim(),
          'bookTitle': entry.bookTitle,
          'createdAt': entry.createdAt,
        },
        where: 'id = ?',
        whereArgs: [existing.first['id']],
      );
    } else {
      await db.insert('dictionary', entry.toMap());
    }
    await _markDirty('dictionary', cleanSource.toLowerCase());
  }

  Future<List<DictionaryEntry>> getDictionaryEntries({String query = ''}) async {
    final db = await database;
    final clean = query.trim();
    final rows = clean.isEmpty
        ? await db.query('dictionary', orderBy: 'createdAt DESC, id DESC')
        : await db.query(
            'dictionary',
            where: 'sourceText LIKE ? OR translatedText LIKE ?',
            whereArgs: ['%$clean%', '%$clean%'],
            orderBy: 'createdAt DESC, id DESC',
          );
    return rows.map((e) => DictionaryEntry.fromMap(e)).toList();
  }

  Future<void> deleteDictionaryEntry(int id) async {
    final db = await database;
    final rows = await db.query(
      'dictionary',
      columns: ['sourceText'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    await db.delete('dictionary', where: 'id = ?', whereArgs: [id]);
    if (rows.isNotEmpty) {
      final source = rows.first['sourceText']?.toString().trim() ?? '';
      if (source.isNotEmpty) {
        await _markDirty('dictionary', source.toLowerCase(), deleted: true);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Синхронизация (dirty-очередь, payload, применение удалённых изменений)
  // ---------------------------------------------------------------------------

  Future<void> _markDirty(
    String collection,
    String itemId, {
    bool deleted = false,
    int? timestamp,
  }) async {
    if (itemId.isEmpty) return;
    final db = await database;
    final ts = timestamp ?? DateTime.now().millisecondsSinceEpoch;
    await db.insert(
      'sync_dirty',
      {
        'collection': collection,
        'itemId': itemId,
        'updatedAt': ts,
        'deleted': deleted ? 1 : 0,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<Map<String, dynamic>>> getDirtyEntries() async {
    final db = await database;
    final rows = await db.query('sync_dirty', orderBy: 'updatedAt ASC');
    return rows.map((r) => Map<String, dynamic>.from(r)).toList();
  }

  Future<void> clearDirty(
    String collection,
    String itemId,
    int sentUpdatedAt,
  ) async {
    final db = await database;
    await db.delete(
      'sync_dirty',
      where: 'collection = ? AND itemId = ? AND updatedAt = ?',
      whereArgs: [collection, itemId, sentUpdatedAt],
    );
  }

  Future<int> getSyncMetaUpdatedAt(String itemKey) async {
    final db = await database;
    final rows = await db.query(
      'sync_meta',
      where: 'itemKey = ?',
      whereArgs: [itemKey],
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    return (rows.first['updatedAt'] as int?) ?? 0;
  }

  Future<void> setSyncMetaUpdatedAt(String itemKey, int updatedAt) async {
    final db = await database;
    await db.insert(
      'sync_meta',
      {'itemKey': itemKey, 'updatedAt': updatedAt},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<String?> getSyncState(String key) async {
    final db = await database;
    final rows = await db.query(
      'sync_state',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value']?.toString();
  }

  Future<void> setSyncState(String key, String value) async {
    final db = await database;
    await db.insert(
      'sync_state',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> resetSyncPullCursor() => setSyncState('last_pull_at', '0');

  // --- файловая синхронизация (картинки комиксов, оригиналы книг) ---

  Future<String?> relativeDocsPath(String absolutePath) async {
    if (absolutePath.isEmpty) return null;
    try {
      final docs = await getApplicationDocumentsDirectory();
      final rel = relative(absolutePath, from: docs.path);
      if (rel.startsWith('..')) return null;
      return rel.replaceAll('\\', '/');
    } catch (_) {
      return null;
    }
  }

  Future<String> absoluteDocsPath(String relativeKey) async {
    final docs = await getApplicationDocumentsDirectory();
    return joinAll([docs.path, ...relativeKey.split('/')]);
  }

  Future<void> registerSyncFile(String fileKey, {String bookId = ''}) async {
    if (fileKey.isEmpty) return;
    final db = await database;
    await db.insert(
      'sync_files',
      {
        'fileKey': fileKey,
        'bookId': bookId,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
        'deleted': 0,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> markSyncFileDeleted(String fileKey) async {
    if (fileKey.isEmpty) return;
    final db = await database;
    final existing = await db.query(
      'sync_files',
      columns: ['bookId'],
      where: 'fileKey = ?',
      whereArgs: [fileKey],
      limit: 1,
    );
    final bookId = existing.isNotEmpty
        ? (existing.first['bookId']?.toString() ?? '')
        : '';
    await db.insert(
      'sync_files',
      {
        'fileKey': fileKey,
        'bookId': bookId,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
        'deleted': 1,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<Map<String, dynamic>>> getDirtySyncFiles() async {
    final db = await database;
    final rows = await db.query('sync_files', orderBy: 'updatedAt ASC');
    return rows.map((r) => Map<String, dynamic>.from(r)).toList();
  }

  Future<void> clearSyncFileDirty(String fileKey, int sentUpdatedAt) async {
    final db = await database;
    await db.delete(
      'sync_files',
      where: 'fileKey = ? AND updatedAt = ?',
      whereArgs: [fileKey, sentUpdatedAt],
    );
  }

  Future<Map<String, int>> getRemoteSyncFiles() async {
    final db = await database;
    final rows = await db.query('sync_files_remote');
    return {
      for (final r in rows)
        (r['fileKey']?.toString() ?? ''):
            (r['updatedAt'] as int?) ?? 0,
    };
  }

  Future<void> setRemoteSyncFile(String fileKey, int updatedAt) async {
    final db = await database;
    await db.insert(
      'sync_files_remote',
      {'fileKey': fileKey, 'updatedAt': updatedAt},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteRemoteSyncFile(String fileKey) async {
    final db = await database;
    await db.delete(
      'sync_files_remote',
      where: 'fileKey = ?',
      whereArgs: [fileKey],
    );
  }

  Future<void> markAllRemoteFilesDirty() async {
    final db = await database;
    final rows = await db.query('sync_files_remote');
    for (final r in rows) {
      final key = r['fileKey']?.toString() ?? '';
      if (key.isNotEmpty) {
        await registerSyncFile(key);
      }
    }
  }

  /// Сохраняет исходный файл книги в постоянную папку приложения
  /// и регистрирует его к выгрузке в личный бэкап.
  Future<String?> saveOriginalFile(
    String bookId,
    String fileName,
    List<int> bytes,
  ) async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory(join(docs.path, 'originals'));
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      var ext = '';
      final dot = fileName.lastIndexOf('.');
      if (dot >= 0) {
        ext = fileName.substring(dot).toLowerCase();
      }
      if (ext.length > 12 ||
          !RegExp(r'^\.[a-z0-9]+$').hasMatch(ext)) {
        ext = '.bin';
      }
      final relKey = 'originals/$bookId$ext';
      final absPath = join(docs.path, 'originals', '$bookId$ext');
      await File(absPath).writeAsBytes(bytes, flush: false);
      await registerSyncFile(relKey, bookId: bookId);
      return relKey;
    } catch (_) {
      return null;
    }
  }

  /// Страховка для данных, созданных до появления файловой синхронизации:
  /// ставит в очередь страницы комиксов и сохранённые оригиналы книг.
  Future<void> ensureFilesAndComicPagesQueued() async {
    final db = await database;
    final pages = await db.query(
      'comic_pages',
      columns: ['bookId', 'pageIndex', 'imagePath'],
    );
    for (final page in pages) {
      final bookId = page['bookId']?.toString() ?? '';
      final pageIndex = page['pageIndex']?.toString() ?? '';
      if (bookId.isEmpty || pageIndex.isEmpty) continue;
      final itemKey = 'comic_pages|$bookId:$pageIndex';
      if (await getSyncMetaUpdatedAt(itemKey) == 0) {
        await _markDirty('comic_pages', '$bookId:$pageIndex', timestamp: 1);
      }
      final rel =
          await relativeDocsPath(page['imagePath']?.toString() ?? '');
      if (rel == null || rel.isEmpty) continue;
      final dirtyRows = await db.query(
        'sync_files',
        columns: ['fileKey'],
        where: 'fileKey = ?',
        whereArgs: [rel],
        limit: 1,
      );
      final remoteRows = await db.query(
        'sync_files_remote',
        columns: ['fileKey'],
        where: 'fileKey = ?',
        whereArgs: [rel],
        limit: 1,
      );
      if (dirtyRows.isEmpty && remoteRows.isEmpty) {
        await registerSyncFile(rel, bookId: bookId);
      }
    }
    try {
      final docs = await getApplicationDocumentsDirectory();
      final originals = Directory(join(docs.path, 'originals'));
      if (await originals.exists()) {
        await for (final entity in originals.list()) {
          if (entity is! File) continue;
          final rel = await relativeDocsPath(entity.path);
          if (rel == null || rel.isEmpty) continue;
          final dirtyRows = await db.query(
            'sync_files',
            columns: ['fileKey'],
            where: 'fileKey = ?',
            whereArgs: [rel],
            limit: 1,
          );
          final remoteRows = await db.query(
            'sync_files_remote',
            columns: ['fileKey'],
            where: 'fileKey = ?',
            whereArgs: [rel],
            limit: 1,
          );
          if (dirtyRows.isEmpty && remoteRows.isEmpty) {
            final base = entity.uri.pathSegments.last;
            var bookId = base;
            final dot = base.lastIndexOf('.');
            if (dot > 0) bookId = base.substring(0, dot);
            await registerSyncFile(rel, bookId: bookId);
          }
        }
      }
    } catch (_) {}
  }

  /// Для восстановленных комиксов проставляет обложку из первой страницы.
  Future<void> refreshComicCoverPaths() async {
    final db = await database;
    final rows = await db.query(
      'books',
      columns: ['id', 'coverPath', 'totalPages'],
      where: "coverPath = '' AND totalPages > 0",
    );
    for (final r in rows) {
      final bookId = r['id']?.toString() ?? '';
      if (bookId.isEmpty) continue;
      final pages = await db.query(
        'comic_pages',
        columns: ['imagePath'],
        where: 'bookId = ?',
        whereArgs: [bookId],
        orderBy: 'pageIndex ASC',
        limit: 1,
      );
      if (pages.isNotEmpty) {
        final path = pages.first['imagePath']?.toString() ?? '';
        if (path.isNotEmpty && File(path).existsSync()) {
          await db.update(
            'books',
            {'coverPath': path},
            where: 'id = ?',
            whereArgs: [bookId],
          );
        }
      }
    }
  }

  /// Собирает JSON-полезную нагрузку элемента для отправки на сервер.
  Future<Map<String, dynamic>?> buildSyncPayload(
    String collection,
    String itemId,
  ) async {
    final db = await database;
    switch (collection) {
      case 'books':
        final rows = await db.query(
          'books',
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        );
        if (rows.isEmpty) return null;
        final map = Map<String, dynamic>.from(rows.first);
        map.remove('coverPath');
        return map;
      case 'bookmarks':
        final rows = await db.query(
          'bookmarks',
          where: 'syncId = ?',
          whereArgs: [itemId],
          limit: 1,
        );
        if (rows.isEmpty) return null;
        return Map<String, dynamic>.from(rows.first)..remove('id');
      case 'dictionary':
        final rows = await db.query(
          'dictionary',
          where: 'LOWER(sourceText) = LOWER(?)',
          whereArgs: [itemId],
          limit: 1,
        );
        if (rows.isEmpty) return null;
        final r = rows.first;
        return {
          'sourceText': r['sourceText'],
          'translatedText': r['translatedText'],
          'bookTitle': r['bookTitle'],
          'createdAt': r['createdAt'],
        };
      case 'book_content':
        final chapters = await db.query(
          'chapters',
          where: 'bookId = ?',
          whereArgs: [itemId],
          orderBy: 'chapterIndex ASC',
        );
        final paragraphs = await db.query(
          'paragraphs',
          where: 'bookId = ?',
          whereArgs: [itemId],
          orderBy: 'chapterIndex ASC, orderIndex ASC',
        );
        return {
          'chapters': chapters
              .map((r) => Map<String, dynamic>.from(r))
              .toList(),
          'paragraphs': paragraphs.map((r) {
            final map = Map<String, dynamic>.from(r);
            map.remove('id');
            return map;
          }).toList(),
        };
      case 'comic_pages':
        final sep = itemId.lastIndexOf(':');
        if (sep <= 0) return null;
        final bookId = itemId.substring(0, sep);
        final pageIndex = int.tryParse(itemId.substring(sep + 1));
        if (pageIndex == null) return null;
        final rows = await db.query(
          'comic_pages',
          where: 'bookId = ? AND pageIndex = ?',
          whereArgs: [bookId, pageIndex],
          limit: 1,
        );
        if (rows.isEmpty) return null;
        final r = rows.first;
        final imageKey =
            await relativeDocsPath(r['imagePath']?.toString() ?? '') ?? '';
        return {
          'bookId': bookId,
          'chapterIndex': r['chapterIndex'],
          'pageIndex': r['pageIndex'],
          'imageKey': imageKey,
          'width': r['width'],
          'height': r['height'],
          'regionsJson': r['regionsJson'] ?? '',
          'updatedAt': r['updatedAt'] ?? 0,
        };
    }
    return null;
  }

  /// Помечает все локальные данные как изменённые (для первого синка
  /// после входа в аккаунт), используя их естественные метки времени.
  Future<void> markAllLocalDirty() async {
    final db = await database;
    final books = await db.query(
      'books',
      columns: ['id', 'lastReadAt'],
    );
    for (final b in books) {
      final id = b['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final ts = (b['lastReadAt'] as int?) ?? 1;
      final safeTs = ts > 0 ? ts : 1;
      await _markDirty('books', id, timestamp: safeTs);
      await _markDirty('book_content', id, timestamp: safeTs);
    }
    final bookmarks = await db.query(
      'bookmarks',
      columns: ['syncId', 'createdAt', 'updatedAt'],
    );
    for (final b in bookmarks) {
      final syncId = b['syncId']?.toString() ?? '';
      if (syncId.isEmpty) continue;
      final u = (b['updatedAt'] as int?) ?? 0;
      final c = (b['createdAt'] as int?) ?? 0;
      final ts = u > 0 ? u : (c > 0 ? c : 1);
      await _markDirty('bookmarks', syncId, timestamp: ts);
    }
    final dict = await db.query(
      'dictionary',
      columns: ['sourceText', 'createdAt'],
    );
    for (final d in dict) {
      final source = d['sourceText']?.toString().trim() ?? '';
      if (source.isEmpty) continue;
      final ts = (d['createdAt'] as int?) ?? 1;
      await _markDirty(
        'dictionary',
        source.toLowerCase(),
        timestamp: ts > 0 ? ts : 1,
      );
    }
    // Страницы комиксов и их картинки.
    final comicPages = await db.query(
      'comic_pages',
      columns: ['bookId', 'pageIndex', 'imagePath'],
    );
    for (final page in comicPages) {
      final bookId = page['bookId']?.toString() ?? '';
      final pageIndex = page['pageIndex']?.toString() ?? '';
      if (bookId.isEmpty || pageIndex.isEmpty) continue;
      await _markDirty('comic_pages', '$bookId:$pageIndex', timestamp: 1);
      final rel =
          await relativeDocsPath(page['imagePath']?.toString() ?? '');
      if (rel != null && rel.isNotEmpty) {
        await registerSyncFile(rel, bookId: bookId);
      }
    }
    // Оригиналы книг, если сохранялись локально.
    try {
      final docs = await getApplicationDocumentsDirectory();
      final originals = Directory(join(docs.path, 'originals'));
      if (await originals.exists()) {
        await for (final entity in originals.list()) {
          if (entity is File) {
            final rel = await relativeDocsPath(entity.path);
            if (rel != null) {
              final base = entity.uri.pathSegments.last;
              var bookId = base;
              final dot = base.lastIndexOf('.');
              if (dot > 0) bookId = base.substring(0, dot);
              await registerSyncFile(rel, bookId: bookId);
            }
          }
        }
      }
    } catch (_) {}
  }

  /// Применяет элемент, полученный с сервера. Локальные версии новее
  /// (по updatedAt) не перезаписываются.
  Future<void> applyRemoteSyncItem({
    required String collection,
    required String itemId,
    required int updatedAt,
    required bool deleted,
    required Map<String, dynamic> data,
  }) async {
    final db = await database;
    final itemKey = '$collection|$itemId';
    final localMeta = await getSyncMetaUpdatedAt(itemKey);
    if (localMeta > updatedAt) return;

    switch (collection) {
      case 'books':
        if (deleted) {
          await _deleteBookInternal(itemId);
        } else {
          final existingRows = await db.query(
            'books',
            where: 'id = ?',
            whereArgs: [itemId],
            limit: 1,
          );
          final incomingMap = <String, dynamic>{...data, 'id': itemId};
          incomingMap.remove('coverPath');
          final incoming = Book.fromMap(incomingMap);
          if (existingRows.isEmpty) {
            final toInsert = incoming.toMap()..['coverPath'] = '';
            await db.insert(
              'books',
              toInsert,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          } else {
            final existing = Book.fromMap(existingRows.first);
            final merged = incoming.copyWith(
              coverBase64: incoming.coverBase64 ?? existing.coverBase64,
              coverPath: existing.coverPath.isNotEmpty
                  ? existing.coverPath
                  : incoming.coverPath,
            );
            final map = merged.toMap()..remove('id');
            await db.update(
              'books',
              map,
              where: 'id = ?',
              whereArgs: [itemId],
            );
          }
        }
        break;
      case 'bookmarks':
        if (deleted) {
          await db.delete(
            'bookmarks',
            where: 'syncId = ?',
            whereArgs: [itemId],
          );
        } else {
          final map = <String, dynamic>{
            ...data,
            'syncId': itemId,
            'updatedAt': updatedAt,
          };
          map.remove('id');
          final bm = BookBookmark.fromMap(map);
          final existingRows = await db.query(
            'bookmarks',
            columns: ['id'],
            where: 'syncId = ?',
            whereArgs: [itemId],
            limit: 1,
          );
          if (existingRows.isEmpty) {
            await db.insert('bookmarks', bm.toMap()..remove('id'));
          } else {
            await db.update(
              'bookmarks',
              bm.toMap()..remove('id'),
              where: 'id = ?',
              whereArgs: [existingRows.first['id']],
            );
          }
        }
        break;
      case 'dictionary':
        if (deleted) {
          await db.delete(
            'dictionary',
            where: 'LOWER(sourceText) = LOWER(?)',
            whereArgs: [itemId],
          );
        } else {
          final source = (data['sourceText'] ?? itemId).toString();
          if (source.trim().isEmpty) break;
          final existingRows = await db.query(
            'dictionary',
            columns: ['id'],
            where: 'LOWER(sourceText) = LOWER(?)',
            whereArgs: [itemId],
            limit: 1,
          );
          final values = {
            'sourceText': source,
            'translatedText': (data['translatedText'] ?? '').toString(),
            'bookTitle': (data['bookTitle'] ?? '').toString(),
            'createdAt':
                (data['createdAt'] as num?)?.toInt() ?? updatedAt,
          };
          if (existingRows.isEmpty) {
            await db.insert('dictionary', values);
          } else {
            await db.update(
              'dictionary',
              values,
              where: 'id = ?',
              whereArgs: [existingRows.first['id']],
            );
          }
        }
        break;
      case 'book_content':
        if (!deleted) {
          await _applyRemoteBookContent(itemId, data);
        }
        break;
      case 'comic_pages':
        {
          final bookId = (data['bookId'] ?? '').toString();
          final pageIndex =
              (data['pageIndex'] as num?)?.toInt() ?? -1;
          if (bookId.isEmpty || pageIndex < 0) break;
          if (deleted) {
            await db.delete(
              'comic_pages',
              where: 'bookId = ? AND pageIndex = ?',
              whereArgs: [bookId, pageIndex],
            );
          } else {
            final imageKey = (data['imageKey'] ?? '').toString();
            final imagePath = imageKey.isNotEmpty
                ? await absoluteDocsPath(imageKey)
                : '';
            final values = {
              'bookId': bookId,
              'chapterIndex': (data['chapterIndex'] as num?)?.toInt() ?? 0,
              'pageIndex': pageIndex,
              'imagePath': imagePath,
              'width': (data['width'] as num?)?.toInt() ?? 0,
              'height': (data['height'] as num?)?.toInt() ?? 0,
              'regionsJson': (data['regionsJson'] ?? '').toString(),
              'updatedAt': (data['updatedAt'] as num?)?.toInt() ?? updatedAt,
            };
            // Не перезаписываем локальный путь, если файл уже есть на месте.
            final existing = await db.query(
              'comic_pages',
              columns: ['id', 'imagePath'],
              where: 'bookId = ? AND pageIndex = ?',
              whereArgs: [bookId, pageIndex],
              limit: 1,
            );
            if (existing.isEmpty) {
              await db.insert('comic_pages', values);
            } else {
              final localPath =
                  existing.first['imagePath']?.toString() ?? '';
              if (localPath.isNotEmpty &&
                  File(localPath).existsSync()) {
                values['imagePath'] = localPath;
              }
              await db.update(
                'comic_pages',
                values,
                where: 'id = ?',
                whereArgs: [existing.first['id']],
              );
            }
          }
          break;
        }
    }
    await setSyncMetaUpdatedAt(itemKey, updatedAt);
  }

  Future<void> _applyRemoteBookContent(
    String bookId,
    Map<String, dynamic> data,
  ) async {
    final db = await database;
    final chapters = (data['chapters'] as List?) ?? const [];
    final paragraphs = (data['paragraphs'] as List?) ?? const [];
    if (chapters.isEmpty && paragraphs.isEmpty) return;
    final existingCount = Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM paragraphs WHERE bookId = ?',
            [bookId],
          ),
        ) ??
        0;

    await db.transaction((txn) async {
      if (existingCount == 0) {
        for (final raw in chapters) {
          if (raw is! Map) continue;
          final map = Map<String, dynamic>.from(raw);
          map['bookId'] = bookId;
          await txn.insert(
            'chapters',
            map,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        final batch = txn.batch();
        for (final raw in paragraphs) {
          if (raw is! Map) continue;
          final map = Map<String, dynamic>.from(raw);
          map.remove('id');
          map['bookId'] = bookId;
          batch.insert('paragraphs', map);
        }
        await batch.commit(noResult: true);
      } else {
        for (final raw in chapters) {
          if (raw is! Map) continue;
          final map = Map<String, dynamic>.from(raw);
          map['bookId'] = bookId;
          await txn.update(
            'chapters',
            {'status': map['status'] ?? 0, 'title': map['title'] ?? ''},
            where: 'bookId = ? AND chapterIndex = ?',
            whereArgs: [bookId, map['chapterIndex']],
          );
        }
        for (final raw in paragraphs) {
          if (raw is! Map) continue;
          final map = Map<String, dynamic>.from(raw);
          map.remove('id');
          map['bookId'] = bookId;
          final translated = (map['translatedText'] as String?) ?? '';
          if (translated.trim().isEmpty) continue;
          final existing = await txn.query(
            'paragraphs',
            columns: ['id', 'translatedText'],
            where: 'bookId = ? AND chapterIndex = ? AND orderIndex = ?',
            whereArgs: [
              bookId,
              map['chapterIndex'],
              map['orderIndex'],
            ],
            limit: 1,
          );
          if (existing.isEmpty) {
            await txn.insert('paragraphs', map);
          } else {
            final localTr =
                (existing.first['translatedText'] as String?) ?? '';
            if (localTr.trim().isEmpty) {
              await txn.update(
                'paragraphs',
                {
                  'translatedText': map['translatedText'],
                  'wordAlignJson': map['wordAlignJson'],
                },
                where: 'id = ?',
                whereArgs: [existing.first['id']],
              );
            }
          }
        }
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Общая библиотека: подготовка публикации и импорт чужой книги
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>?> buildPublishPayload(String bookId) async {
    final db = await database;
    final bookRows = await db.query(
      'books',
      where: 'id = ?',
      whereArgs: [bookId],
      limit: 1,
    );
    if (bookRows.isEmpty) return null;
    final bookMap = Map<String, dynamic>.from(bookRows.first);
    final coverBase64 = bookMap['coverBase64']?.toString() ?? '';
    bookMap.remove('coverPath');
    // Личный прогресс другому пользователю не нужен.
    bookMap['lastChapterIndex'] = 0;
    bookMap['lastPageIndex'] = 0;
    bookMap['lastScrollOffset'] = 0.0;
    bookMap['lastParagraphOrder'] = -1;
    bookMap['lastParagraphFraction'] = 0.0;
    bookMap['lastReadAt'] = 0;

    final chapters = await db.query(
      'chapters',
      where: 'bookId = ?',
      whereArgs: [bookId],
      orderBy: 'chapterIndex ASC',
    );
    final paragraphs = await db.query(
      'paragraphs',
      where: 'bookId = ?',
      whereArgs: [bookId],
      orderBy: 'chapterIndex ASC, orderIndex ASC',
    );
    final pages = await db.query(
      'comic_pages',
      where: 'bookId = ?',
      whereArgs: [bookId],
      orderBy: 'pageIndex ASC',
    );

    final files = <String>[];
    if (coverBase64.isNotEmpty) files.add('cover.jpg');
    final comicPages = <Map<String, dynamic>>[];
    for (final p in pages) {
      final imageKey =
          await relativeDocsPath(p['imagePath']?.toString() ?? '');
      if (imageKey == null || imageKey.isEmpty) continue;
      if (!files.contains(imageKey)) files.add(imageKey);
      comicPages.add({
        'chapterIndex': p['chapterIndex'],
        'pageIndex': p['pageIndex'],
        'width': p['width'],
        'height': p['height'],
        'imageKey': imageKey,
        'regionsJson': p['regionsJson'] ?? '',
      });
    }

    return {
      'title': bookMap['title'],
      'author': bookMap['author'] ?? '',
      'series': bookMap['series'] ?? '',
      'series_index': bookMap['seriesIndex'] ?? 0,
      'format': (bookMap['format'] ?? 'FB2').toString(),
      'coverBase64': coverBase64,
      'data': {
        'book': bookMap,
        'chapters': chapters
            .map((r) => Map<String, dynamic>.from(r))
            .toList(),
        'paragraphs': paragraphs.map((r) {
          final m = Map<String, dynamic>.from(r);
          m.remove('id');
          return m;
        }).toList(),
        'comic_pages': comicPages,
      },
      'files': files,
    };
  }

  Future<String> importPublishedBook({
    required Map<String, dynamic> data,
    Uint8List? coverBytes,
    required Map<String, Uint8List> filesByPath,
  }) async {
    final bookMap = Map<String, dynamic>.from((data['book'] as Map?) ?? {});
    final format = (bookMap['format'] ?? 'FB2').toString().toUpperCase();
    final isComic = format == 'CBZ' || format == 'CBR';
    final newId =
        '${DateTime.now().millisecondsSinceEpoch}-${math.Random().nextInt(99999)}';
    final docs = await getApplicationDocumentsDirectory();
    final chaptersRaw = (data['chapters'] as List?) ?? const [];
    final paragraphsRaw = (data['paragraphs'] as List?) ?? const [];
    final pagesRaw = (data['comic_pages'] as List?) ?? const [];

    final chapters = <Chapter>[];
    for (final raw in chaptersRaw) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      map['bookId'] = newId;
      chapters.add(Chapter.fromMap(map));
    }
    final paragraphs = <ParagraphItem>[];
    for (final raw in paragraphsRaw) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      map['bookId'] = newId;
      map.remove('id');
      paragraphs.add(ParagraphItem.fromMap(map));
    }

    final pages = <ComicPage>[];
    if (isComic && pagesRaw.isNotEmpty) {
      final dir = Directory(join(docs.path, 'comics', newId));
      await dir.create(recursive: true);
      for (final raw in pagesRaw) {
        if (raw is! Map) continue;
        final pageIndex =
            (raw['pageIndex'] as num?)?.toInt() ?? pages.length;
        final chapterIndex = (raw['chapterIndex'] as num?)?.toInt() ?? 0;
        final imageKey = (raw['imageKey'] ?? '').toString();
        var ext = '.jpg';
        final dot = imageKey.lastIndexOf('.');
        if (dot >= 0) {
          final candidate = imageKey.substring(dot).toLowerCase();
          if (RegExp(r'^\.[a-z0-9]+$').hasMatch(candidate)) ext = candidate;
        }
        final chapterDir = Directory(join(dir.path, 'ch$chapterIndex'));
        if (!await chapterDir.exists()) {
          await chapterDir.create(recursive: true);
        }
        final absPath = join(
          chapterDir.path,
          '${pageIndex.toString().padLeft(4, '0')}$ext',
        );
        final bytes = filesByPath[imageKey];
        if (bytes != null && bytes.isNotEmpty) {
          await File(absPath).writeAsBytes(bytes, flush: false);
        }
        pages.add(
          ComicPage(
            bookId: newId,
            chapterIndex: chapterIndex,
            pageIndex: pageIndex,
            imagePath: absPath,
            width: (raw['width'] as num?)?.toInt() ?? 0,
            height: (raw['height'] as num?)?.toInt() ?? 0,
            regionsJson: (raw['regionsJson'] ?? '').toString(),
          ),
        );
      }
    }

    bookMap['id'] = newId;
    bookMap['coverPath'] = isComic && pages.isNotEmpty
        ? pages.first.imagePath
        : '';
    bookMap['coverBase64'] =
        coverBytes != null ? base64Encode(coverBytes) : bookMap['coverBase64'];
    bookMap['lastChapterIndex'] = 0;
    bookMap['lastPageIndex'] = 0;
    bookMap['lastScrollOffset'] = 0.0;
    bookMap['lastParagraphOrder'] = -1;
    bookMap['lastParagraphFraction'] = 0.0;
    bookMap['lastReadAt'] = 0;
    if (chapters.isNotEmpty) bookMap['totalChapters'] = chapters.length;
    bookMap['totalPages'] = isComic ? pages.length : 0;
    final book = Book.fromMap(bookMap);

    if (isComic) {
      await insertComicWithPages(book, chapters, pages);
    } else {
      await insertBookWithChapters(book, chapters, paragraphs);
    }
    return newId;
  }
}
