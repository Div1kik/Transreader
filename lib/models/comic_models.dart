import 'dart:convert';

/// Один текстовый фрагмент (реплика/подпись) на странице комикса.
/// Координаты нормализованы относительно размера изображения (0..1).
class ComicTextRegion {
  final double left;
  final double top;
  final double right;
  final double bottom;
  final String sourceText;
  final String translatedText;

  /// Цвет фона «пузыря» (ARGB int), подобранный по пикселям изображения.
  final int bgColor;

  /// Цвет текста (ARGB int), контрастный к фону.
  final int textColor;

  const ComicTextRegion({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    required this.sourceText,
    this.translatedText = '',
    this.bgColor = 0xFFFFFFFF,
    this.textColor = 0xFF111111,
  });

  double get width => (right - left).clamp(0.0, 1.0);
  double get height => (bottom - top).clamp(0.0, 1.0);
  bool get hasTranslation => translatedText.trim().isNotEmpty;

  ComicTextRegion copyWith({
    double? left,
    double? top,
    double? right,
    double? bottom,
    String? sourceText,
    String? translatedText,
    int? bgColor,
    int? textColor,
  }) {
    return ComicTextRegion(
      left: left ?? this.left,
      top: top ?? this.top,
      right: right ?? this.right,
      bottom: bottom ?? this.bottom,
      sourceText: sourceText ?? this.sourceText,
      translatedText: translatedText ?? this.translatedText,
      bgColor: bgColor ?? this.bgColor,
      textColor: textColor ?? this.textColor,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'l': left,
      't': top,
      'r': right,
      'b': bottom,
      's': sourceText,
      'tr': translatedText,
      'bg': bgColor,
      'fg': textColor,
    };
  }

  factory ComicTextRegion.fromJson(Map<String, dynamic> map) {
    return ComicTextRegion(
      left: ((map['l'] as num?) ?? 0).toDouble(),
      top: ((map['t'] as num?) ?? 0).toDouble(),
      right: ((map['r'] as num?) ?? 0).toDouble(),
      bottom: ((map['b'] as num?) ?? 0).toDouble(),
      sourceText: (map['s'] as String?) ?? '',
      translatedText: (map['tr'] as String?) ?? '',
      bgColor: (map['bg'] as int?) ?? 0xFFFFFFFF,
      textColor: (map['fg'] as int?) ?? 0xFF111111,
    );
  }

  static List<ComicTextRegion> decodeList(String raw) {
    if (raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final result = <ComicTextRegion>[];
      for (final item in decoded) {
        if (item is Map) {
          result.add(
            ComicTextRegion.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
      return result;
    } catch (_) {
      return const [];
    }
  }

  static String encodeList(List<ComicTextRegion> regions) {
    return jsonEncode(regions.map((r) => r.toJson()).toList());
  }
}

/// Задание фоновой очереди перевода страниц комикса.
/// Хранится в БД, поэтому переживает закрытие читалки и перезапуск приложения.
class ComicQueueJob {
  final int? id;
  final String bookId;
  final int pageId;
  final int pageIndex;
  final int chapterIndex;

  /// pending | running | error
  final String status;
  final String error;
  final int attempts;
  final String targetLanguage;
  final String ocrScript;
  final String label;
  final int createdAt;
  final int updatedAt;

  const ComicQueueJob({
    this.id,
    required this.bookId,
    required this.pageId,
    required this.pageIndex,
    required this.chapterIndex,
    this.status = 'pending',
    this.error = '',
    this.attempts = 0,
    required this.targetLanguage,
    required this.ocrScript,
    this.label = '',
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  bool get isPending => status == 'pending';
  bool get isRunning => status == 'running';
  bool get isError => status == 'error';

  Map<String, dynamic> toMap() {
    return {
      if (id != null) 'id': id,
      'bookId': bookId,
      'pageId': pageId,
      'pageIndex': pageIndex,
      'chapterIndex': chapterIndex,
      'status': status,
      'error': error,
      'attempts': attempts,
      'targetLanguage': targetLanguage,
      'ocrScript': ocrScript,
      'label': label,
      'createdAt': createdAt,
      'updatedAt': updatedAt,
    };
  }

  factory ComicQueueJob.fromMap(Map<String, dynamic> map) {
    return ComicQueueJob(
      id: map['id'] as int?,
      bookId: (map['bookId'] as String?) ?? '',
      pageId: (map['pageId'] as int?) ?? 0,
      pageIndex: (map['pageIndex'] as int?) ?? 0,
      chapterIndex: (map['chapterIndex'] as int?) ?? 0,
      status: (map['status'] as String?) ?? 'pending',
      error: (map['error'] as String?) ?? '',
      attempts: (map['attempts'] as int?) ?? 0,
      targetLanguage: (map['targetLanguage'] as String?) ?? 'Russian',
      ocrScript: (map['ocrScript'] as String?) ?? 'Латиница (EN, RU, EU)',
      label: (map['label'] as String?) ?? '',
      createdAt: (map['createdAt'] as int?) ?? 0,
      updatedAt: (map['updatedAt'] as int?) ?? 0,
    );
  }
}

class ComicPage {
  final int? id;
  final String bookId;
  final int chapterIndex;
  final int pageIndex;
  final String imagePath;
  final int width;
  final int height;
  final String regionsJson;
  final int updatedAt;

  const ComicPage({
    this.id,
    required this.bookId,
    required this.chapterIndex,
    required this.pageIndex,
    required this.imagePath,
    this.width = 0,
    this.height = 0,
    this.regionsJson = '',
    this.updatedAt = 0,
  });

  List<ComicTextRegion> get regions => ComicTextRegion.decodeList(regionsJson);
  bool get isTranslated => regions.any((r) => r.hasTranslation);

  ComicPage copyWith({
    int? id,
    String? bookId,
    int? chapterIndex,
    int? pageIndex,
    String? imagePath,
    int? width,
    int? height,
    String? regionsJson,
    int? updatedAt,
  }) {
    return ComicPage(
      id: id ?? this.id,
      bookId: bookId ?? this.bookId,
      chapterIndex: chapterIndex ?? this.chapterIndex,
      pageIndex: pageIndex ?? this.pageIndex,
      imagePath: imagePath ?? this.imagePath,
      width: width ?? this.width,
      height: height ?? this.height,
      regionsJson: regionsJson ?? this.regionsJson,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      if (id != null) 'id': id,
      'bookId': bookId,
      'chapterIndex': chapterIndex,
      'pageIndex': pageIndex,
      'imagePath': imagePath,
      'width': width,
      'height': height,
      'regionsJson': regionsJson,
      'updatedAt': updatedAt,
    };
  }

  factory ComicPage.fromMap(Map<String, dynamic> map) {
    return ComicPage(
      id: map['id'] as int?,
      bookId: (map['bookId'] as String?) ?? '',
      chapterIndex: (map['chapterIndex'] as int?) ?? 0,
      pageIndex: (map['pageIndex'] as int?) ?? 0,
      imagePath: (map['imagePath'] as String?) ?? '',
      width: (map['width'] as int?) ?? 0,
      height: (map['height'] as int?) ?? 0,
      regionsJson: (map['regionsJson'] as String?) ?? '',
      updatedAt: (map['updatedAt'] as int?) ?? 0,
    );
  }
}
