import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:koni_archive/io.dart' as koni_io;
import 'package:koni_archive/koni_archive.dart' as koni;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/book_models.dart';
import '../models/comic_models.dart';

class ParsedComicBundle {
  final Book book;
  final List<Chapter> chapters;
  final List<ComicPage> pages;

  const ParsedComicBundle({
    required this.book,
    required this.chapters,
    required this.pages,
  });
}

/// Одна картинка архива: имя внутри архива и ленивое чтение содержимого.
class _ComicEntry {
  final String name;
  final Future<Uint8List> Function() read;

  const _ComicEntry(this.name, this.read);
}

/// Импорт комиксов/манги из архивов CBZ/ZIP и CBR/RAR.
/// Изображения распаковываются в постоянную папку приложения, чтобы
/// библиотека работала офлайн и после обновлений.
class ComicParser {
  ComicParser._();

  static const Set<String> _imageExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.bmp',
    '.gif',
  };

  static bool isComicFileName(String fileName) {
    final lower = fileName.toLowerCase();
    return lower.endsWith('.cbz') ||
        lower.endsWith('.zip') ||
        lower.endsWith('.cbr') ||
        lower.endsWith('.rar');
  }

  static bool _isImagePath(String path) {
    final ext = p.extension(path).toLowerCase();
    return _imageExtensions.contains(ext);
  }

  static bool _isJunkEntry(String path) {
    final lower = path.toLowerCase();
    final base = p.basename(lower);
    return lower.contains('__macosx/') ||
        base.startsWith('.') ||
        base == 'thumbs.db' ||
        base == 'desktop.ini';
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

  static String _cleanTitle(String raw) {
    return raw
        .replaceAll(RegExp(r'[_]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static Future<({int width, int height})> _readImageSize(
    Uint8List bytes,
  ) async {
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      final size = (width: descriptor.width, height: descriptor.height);
      descriptor.dispose();
      buffer.dispose();
      return size;
    } catch (_) {
      return (width: 0, height: 0);
    }
  }

  /// Импорт из файла на диске. Архив читается по мере распаковки
  /// (случайный доступ к файлу, страницы извлекаются по одной), поэтому
  /// большие тома не загружаются в память целиком.
  static Future<ParsedComicBundle> parseFile({
    required String path,
    required String fileName,
    required String bookId,
    void Function(String status)? onProgress,
  }) {
    return _parseWithOpener(
      open: () => koni_io.openArchiveFile(path),
      fileName: fileName,
      bookId: bookId,
      onProgress: onProgress,
    );
  }

  static Future<ParsedComicBundle> parseBytes({
    required Uint8List bytes,
    required String fileName,
    required String bookId,
    void Function(String status)? onProgress,
  }) {
    return _parseWithOpener(
      open: () => koni.Archive.openBytes(bytes),
      fileName: fileName,
      bookId: bookId,
      onProgress: onProgress,
    );
  }

  static Future<ParsedComicBundle> _parseWithOpener({
    required Future<koni.Archive> Function() open,
    required String fileName,
    required String bookId,
    void Function(String status)? onProgress,
  }) async {
    onProgress?.call('Открываем архив...');
    final koni.Archive archive;
    try {
      // Формат (ZIP/CBZ, RAR/CBR, RAR4/RAR5) определяется по сигнатуре.
      archive = await open();
    } catch (_) {
      throw Exception(
        'Не удалось открыть архив. Поддерживаются CBZ, ZIP и CBR (RAR) с изображениями.',
      );
    }

    try {
      final isRar = archive.format.name == 'rar';
      // Страницы декодируются лениво, по одной при чтении.
      final imageEntries = [
        for (final f in archive.files)
          if (f.isFile && _isImagePath(f.path) && !_isJunkEntry(f.path))
            _ComicEntry(f.path, () => archive.readBytes(f)),
      ];

      if (imageEntries.isEmpty) {
        throw Exception(
          'В архиве не найдено изображений (JPG, PNG, WEBP). Проверьте содержимое CBZ/CBR.',
        );
      }

      // Определяем папки-главы: если изображения лежат в нескольких
      // подпапках, каждая подпапка — отдельная глава.
      final dirSet = <String>{};
      for (final e in imageEntries) {
        final dir = p.dirname(e.name).replaceAll('\\', '/');
        dirSet.add(dir == '.' ? '' : dir);
      }
      final grouped = dirSet.length > 1;

      final groups = <String, List<_ComicEntry>>{};
      for (final e in imageEntries) {
        final dir = p.dirname(e.name).replaceAll('\\', '/');
        final key = grouped ? (dir == '.' ? '' : dir) : '';
        groups.putIfAbsent(key, () => []).add(e);
      }
      final groupKeys = groups.keys.toList()..sort(_naturalCompare);

      final cleanBookTitle = _cleanTitle(
        p.basenameWithoutExtension(fileName),
      );
      final docsDir = await getApplicationDocumentsDirectory();
      final comicDir = Directory(p.join(docsDir.path, 'comics', bookId));
      if (await comicDir.exists()) {
        await comicDir.delete(recursive: true);
      }
      await comicDir.create(recursive: true);

      final chapters = <Chapter>[];
      final pages = <ComicPage>[];
      int globalPageIndex = 0;
      int chapterIndex = 0;

      for (final key in groupKeys) {
        final entries = groups[key]!
          ..sort((a, b) => _naturalCompare(a.name, b.name));

        final String chapterTitle;
        if (grouped && key.isNotEmpty) {
          chapterTitle = _cleanTitle(p.basename(key));
        } else if (grouped) {
          chapterTitle = 'Вступление';
        } else {
          chapterTitle = cleanBookTitle;
        }

        final chapterOutDir = Directory(
          p.join(comicDir.path, 'ch$chapterIndex'),
        );
        await chapterOutDir.create(recursive: true);

        chapters.add(
          Chapter(
            bookId: bookId,
            index: chapterIndex,
            title: chapterTitle,
            status: ChapterStatus.pending,
          ),
        );

        int localIndex = 0;
        for (final entry in entries) {
          final data = await entry.read();
          if (data.isEmpty) continue;

          final ext = p.extension(entry.name).toLowerCase();
          final outPath = p.join(
            chapterOutDir.path,
            '${localIndex.toString().padLeft(4, '0')}$ext',
          );
          await File(outPath).writeAsBytes(data, flush: false);

          final size = await _readImageSize(data);
          pages.add(
            ComicPage(
              bookId: bookId,
              chapterIndex: chapterIndex,
              pageIndex: globalPageIndex,
              imagePath: outPath,
              width: size.width,
              height: size.height,
            ),
          );
          globalPageIndex++;
          localIndex++;
          if (globalPageIndex % 8 == 0) {
            onProgress?.call(
              'Распаковка страниц: $globalPageIndex / ${imageEntries.length}',
            );
          }
        }
        chapterIndex++;
      }

      if (pages.isEmpty) {
        throw Exception('Не удалось распаковать ни одной страницы.');
      }

      final book = Book(
        id: bookId,
        title: cleanBookTitle.isEmpty ? 'Комикс' : cleanBookTitle,
        format: isRar ? 'CBR' : 'CBZ',
        coverPath: pages.first.imagePath,
        totalChapters: chapters.length,
        totalPages: pages.length,
      );

      onProgress?.call('Готово: ${pages.length} страниц');
      return ParsedComicBundle(book: book, chapters: chapters, pages: pages);
    } finally {
      await archive.close();
    }
  }
}
