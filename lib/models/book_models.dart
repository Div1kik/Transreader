import 'dart:convert';

enum ChapterStatus {
  pending,
  inProgress,
  partial,
  completed,
}

class Book {
  final String id;
  final String title;
  final String author;
  final String format;
  final String? coverBase64;
  final int totalChapters;
  final int lastChapterIndex;
  final int lastPageIndex;
  final double lastScrollOffset;

  /// Позиция чтения, не зависящая от режима отображения:
  /// порядковый номер абзаца в главе и доля прокрутки внутри него (0..1).
  final int lastParagraphOrder;
  final double lastParagraphFraction;

  /// Название цикла/серии книг (пусто — вне цикла).
  final String series;

  /// Номер книги в цикле (0 — номер не указан/неизвестен).
  final int seriesIndex;

  /// Когда книгу в последний раз открывали/читали (мс epoch, 0 — никогда).
  final int lastReadAt;

  /// Путь к файлу обложки на диске (для комиксов), если нет coverBase64.
  final String coverPath;

  /// Общее число страниц (комиксы). Для текстовых книг — 0.
  final int totalPages;

  const Book({
    required this.id,
    required this.title,
    this.author = '',
    required this.format,
    this.coverBase64,
    required this.totalChapters,
    this.lastChapterIndex = 0,
    this.lastPageIndex = 0,
    this.lastScrollOffset = 0.0,
    this.lastParagraphOrder = -1,
    this.lastParagraphFraction = 0.0,
    this.series = '',
    this.seriesIndex = 0,
    this.lastReadAt = 0,
    this.coverPath = '',
    this.totalPages = 0,
  });

  bool get isComic => format.toUpperCase() == 'CBZ' || totalPages > 0;

  /// Позиция сохранена старым способом (до появления якоря по абзацу).
  bool get hasLegacyPositionOnly =>
      lastParagraphOrder < 0 &&
      lastParagraphFraction == 0.0 &&
      (lastPageIndex > 0 || lastScrollOffset > 0.0);

  double get readingProgressPercent {
    if (totalPages > 0) {
      return ((lastPageIndex + 1) / totalPages).clamp(0.0, 1.0);
    }
    if (totalChapters <= 0) return 0.0;
    return ((lastChapterIndex + 1) / totalChapters).clamp(0.0, 1.0);
  }

  Book copyWith({
    String? id,
    String? title,
    String? author,
    String? format,
    String? coverBase64,
    int? totalChapters,
    int? lastChapterIndex,
    int? lastPageIndex,
    double? lastScrollOffset,
    int? lastParagraphOrder,
    double? lastParagraphFraction,
    String? series,
    int? seriesIndex,
    int? lastReadAt,
    String? coverPath,
    int? totalPages,
  }) {
    return Book(
      id: id ?? this.id,
      title: title ?? this.title,
      author: author ?? this.author,
      format: format ?? this.format,
      coverBase64: coverBase64 ?? this.coverBase64,
      totalChapters: totalChapters ?? this.totalChapters,
      lastChapterIndex: lastChapterIndex ?? this.lastChapterIndex,
      lastPageIndex: lastPageIndex ?? this.lastPageIndex,
      lastScrollOffset: lastScrollOffset ?? this.lastScrollOffset,
      lastParagraphOrder: lastParagraphOrder ?? this.lastParagraphOrder,
      lastParagraphFraction:
          lastParagraphFraction ?? this.lastParagraphFraction,
      series: series ?? this.series,
      seriesIndex: seriesIndex ?? this.seriesIndex,
      lastReadAt: lastReadAt ?? this.lastReadAt,
      coverPath: coverPath ?? this.coverPath,
      totalPages: totalPages ?? this.totalPages,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'title': title,
      'author': author,
      'format': format,
      'coverBase64': coverBase64,
      'totalChapters': totalChapters,
      'lastChapterIndex': lastChapterIndex,
      'lastPageIndex': lastPageIndex,
      'lastScrollOffset': lastScrollOffset,
      'lastParagraphOrder': lastParagraphOrder,
      'lastParagraphFraction': lastParagraphFraction,
      'series': series,
      'seriesIndex': seriesIndex,
      'lastReadAt': lastReadAt,
      'coverPath': coverPath,
      'totalPages': totalPages,
    };
  }

  factory Book.fromMap(Map<String, dynamic> map) {
    return Book(
      id: map['id'] as String,
      title: map['title'] as String,
      author: (map['author'] as String?) ?? '',
      format: map['format'] as String,
      coverBase64: map['coverBase64'] as String?,
      totalChapters: map['totalChapters'] as int,
      lastChapterIndex: (map['lastChapterIndex'] as int?) ?? 0,
      lastPageIndex: (map['lastPageIndex'] as int?) ?? 0,
      lastScrollOffset: ((map['lastScrollOffset'] as num?) ?? 0.0).toDouble(),
      lastParagraphOrder: (map['lastParagraphOrder'] as int?) ?? -1,
      lastParagraphFraction:
          ((map['lastParagraphFraction'] as num?) ?? 0.0).toDouble(),
      series: (map['series'] as String?) ?? '',
      seriesIndex: (map['seriesIndex'] as int?) ?? 0,
      lastReadAt: (map['lastReadAt'] as int?) ?? 0,
      coverPath: (map['coverPath'] as String?) ?? '',
      totalPages: (map['totalPages'] as int?) ?? 0,
    );
  }
}

class Chapter {
  final String bookId;
  final int index;
  final String title;
  final ChapterStatus status;

  const Chapter({
    required this.bookId,
    required this.index,
    required this.title,
    this.status = ChapterStatus.pending,
  });

  Map<String, dynamic> toMap() {
    return {
      'bookId': bookId,
      'chapterIndex': index,
      'title': title,
      'status': status.index,
    };
  }

  factory Chapter.fromMap(Map<String, dynamic> map) {
    final statusIdx = (map['status'] as int?) ?? 0;
    return Chapter(
      bookId: map['bookId'] as String,
      index: map['chapterIndex'] as int,
      title: map['title'] as String,
      status: ChapterStatus
          .values[statusIdx.clamp(0, ChapterStatus.values.length - 1)],
    );
  }
}

class ParagraphItem {
  final int? id;
  final String bookId;
  final int chapterIndex;
  final int orderIndex;
  final String sourceText;
  final String? translatedText;
  final Map<String, String> wordAlignMap;

  const ParagraphItem({
    this.id,
    required this.bookId,
    required this.chapterIndex,
    required this.orderIndex,
    required this.sourceText,
    this.translatedText,
    this.wordAlignMap = const {},
  });

  bool get isTranslated =>
      translatedText != null && translatedText!.trim().isNotEmpty;

  Map<String, dynamic> toMap() {
    return {
      if (id != null) 'id': id,
      'bookId': bookId,
      'chapterIndex': chapterIndex,
      'orderIndex': orderIndex,
      'sourceText': sourceText,
      'translatedText': translatedText,
      'wordAlignJson': wordAlignMap.isEmpty ? null : jsonEncode(wordAlignMap),
    };
  }

  factory ParagraphItem.fromMap(Map<String, dynamic> map) {
    Map<String, String> parsedAlign = const {};
    final rawJson = map['wordAlignJson'] as String?;
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawJson);
        if (decoded is Map) {
          parsedAlign = decoded.map(
            (k, v) => MapEntry(
              k.toString().toLowerCase().trim(),
              v.toString().toLowerCase().trim(),
            ),
          );
        }
      } catch (_) {}
    }

    return ParagraphItem(
      id: map['id'] as int?,
      bookId: map['bookId'] as String,
      chapterIndex: map['chapterIndex'] as int,
      orderIndex: map['orderIndex'] as int,
      sourceText: map['sourceText'] as String,
      translatedText: map['translatedText'] as String?,
      wordAlignMap: parsedAlign,
    );
  }
}

class DailyReadingStat {
  final String dateKey; // yyyy-MM-dd (локальная дата)
  final int seconds;
  final int pages;

  const DailyReadingStat({
    required this.dateKey,
    this.seconds = 0,
    this.pages = 0,
  });
}

class BookReadingStat {
  final String bookId;
  final int seconds;
  final int pages;
  final int lastReadAt;

  const BookReadingStat({
    required this.bookId,
    this.seconds = 0,
    this.pages = 0,
    this.lastReadAt = 0,
  });
}

class DictionaryEntry {
  final int? id;
  final String sourceText;
  final String translatedText;
  final String bookTitle;
  final int createdAt;

  const DictionaryEntry({
    this.id,
    required this.sourceText,
    required this.translatedText,
    required this.bookTitle,
    required this.createdAt,
  });

  Map<String, dynamic> toMap() {
    return {
      if (id != null) 'id': id,
      'sourceText': sourceText,
      'translatedText': translatedText,
      'bookTitle': bookTitle,
      'createdAt': createdAt,
    };
  }

  factory DictionaryEntry.fromMap(Map<String, dynamic> map) {
    return DictionaryEntry(
      id: map['id'] as int?,
      sourceText: map['sourceText'] as String,
      translatedText: map['translatedText'] as String,
      bookTitle: (map['bookTitle'] as String?) ?? '',
      createdAt: (map['createdAt'] as int?) ?? 0,
    );
  }
}

class BookBookmark {
  final int? id;
  final String bookId;
  final int chapterIndex;
  final String chapterTitle;
  final int pageIndex;

  /// Порядковый номер абзаца в главе (якорь для точного перехода).
  /// -1 — для старых записей, где якорь не сохранялся.
  final int paragraphOrder;
  final String quoteText;
  final String noteText;
  final int colorHex;
  final int createdAt;

  /// Стабильный идентификатор для синхронизации между устройствами.
  final String syncId;

  /// Время последнего изменения (мс epoch) для last-write-wins синка.
  final int updatedAt;

  const BookBookmark({
    this.id,
    required this.bookId,
    required this.chapterIndex,
    required this.chapterTitle,
    this.pageIndex = 0,
    this.paragraphOrder = -1,
    required this.quoteText,
    this.noteText = '',
    this.colorHex = 0xFFFFD54F,
    required this.createdAt,
    this.syncId = '',
    this.updatedAt = 0,
  });

  bool get hasNote => noteText.trim().isNotEmpty;

  BookBookmark copyWith({
    int? id,
    String? bookId,
    int? chapterIndex,
    String? chapterTitle,
    int? pageIndex,
    int? paragraphOrder,
    String? quoteText,
    String? noteText,
    int? colorHex,
    int? createdAt,
    String? syncId,
    int? updatedAt,
  }) {
    return BookBookmark(
      id: id ?? this.id,
      bookId: bookId ?? this.bookId,
      chapterIndex: chapterIndex ?? this.chapterIndex,
      chapterTitle: chapterTitle ?? this.chapterTitle,
      pageIndex: pageIndex ?? this.pageIndex,
      paragraphOrder: paragraphOrder ?? this.paragraphOrder,
      quoteText: quoteText ?? this.quoteText,
      noteText: noteText ?? this.noteText,
      colorHex: colorHex ?? this.colorHex,
      createdAt: createdAt ?? this.createdAt,
      syncId: syncId ?? this.syncId,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      if (id != null) 'id': id,
      'bookId': bookId,
      'chapterIndex': chapterIndex,
      'chapterTitle': chapterTitle,
      'pageIndex': pageIndex,
      'paragraphOrder': paragraphOrder,
      'quoteText': quoteText,
      'noteText': noteText,
      'colorHex': colorHex,
      'createdAt': createdAt,
      'syncId': syncId,
      'updatedAt': updatedAt,
    };
  }

  factory BookBookmark.fromMap(Map<String, dynamic> map) {
    return BookBookmark(
      id: map['id'] as int?,
      bookId: map['bookId'] as String,
      chapterIndex: (map['chapterIndex'] as int?) ?? 0,
      chapterTitle: (map['chapterTitle'] as String?) ?? '',
      pageIndex: (map['pageIndex'] as int?) ?? 0,
      paragraphOrder: (map['paragraphOrder'] as int?) ?? -1,
      quoteText: (map['quoteText'] as String?) ?? '',
      noteText: (map['noteText'] as String?) ?? '',
      colorHex: (map['colorHex'] as int?) ?? 0xFFFFD54F,
      createdAt: (map['createdAt'] as int?) ?? 0,
      syncId: (map['syncId'] as String?) ?? '',
      updatedAt: (map['updatedAt'] as int?) ?? 0,
    );
  }
}
