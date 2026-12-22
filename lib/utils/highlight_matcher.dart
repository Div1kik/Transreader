import 'package:flutter/material.dart';

import '../models/book_models.dart';

/// Диапазон подсветки в исходной строке абзаца.
/// [start] включительно, [end] не включительно.
class HighlightRange {
  final int start;
  final int end;
  final Color color;

  const HighlightRange({
    required this.start,
    required this.end,
    required this.color,
  });
}

class _MappedText {
  final String normalized;
  final List<int> starts;
  final List<int> ends;

  const _MappedText(this.normalized, this.starts, this.ends);
}

/// Ищет в тексте абзаца сохранённые цитаты/заметки и возвращает диапазоны,
/// которые нужно подсветить. Сравнение устойчиво к переносам строк,
/// повторяющимся пробелам (включая неразрывные) и регистру.
class HighlightMatcher {
  HighlightMatcher._();

  static bool _isWhitespace(int c) {
    return c == 0x20 ||
        (c >= 0x09 && c <= 0x0D) ||
        c == 0xA0 ||
        c == 0x1680 ||
        (c >= 0x2000 && c <= 0x200A) ||
        c == 0x2028 ||
        c == 0x2029 ||
        c == 0x202F ||
        c == 0x205F ||
        c == 0x3000;
  }

  static _MappedText _normalizeWithMap(String source) {
    final sb = StringBuffer();
    final starts = <int>[];
    final ends = <int>[];
    final n = source.length;
    int i = 0;
    while (i < n) {
      final c = source.codeUnitAt(i);
      if (_isWhitespace(c)) {
        int j = i + 1;
        while (j < n && _isWhitespace(source.codeUnitAt(j))) {
          j++;
        }
        if (sb.isNotEmpty && j < n) {
          sb.write(' ');
          starts.add(i);
          ends.add(j);
        }
        i = j;
      } else {
        final lower = source[i].toLowerCase();
        for (int k = 0; k < lower.length; k++) {
          sb.write(lower[k]);
          starts.add(i);
          ends.add(i + 1);
        }
        i++;
      }
    }
    return _MappedText(sb.toString(), starts, ends);
  }

  static String _normalizePlain(String source) {
    final sb = StringBuffer();
    final n = source.length;
    int i = 0;
    while (i < n) {
      final c = source.codeUnitAt(i);
      if (_isWhitespace(c)) {
        int j = i + 1;
        while (j < n && _isWhitespace(source.codeUnitAt(j))) {
          j++;
        }
        if (sb.isNotEmpty && j < n) {
          sb.write(' ');
        }
        i = j;
      } else {
        sb.write(source[i].toLowerCase());
        i++;
      }
    }
    return sb.toString();
  }

  static List<HighlightRange> findRanges({
    required String text,
    required List<BookBookmark> bookmarks,
    int? paragraphOrder,
    double opacity = 0.35,
  }) {
    if (text.isEmpty || bookmarks.isEmpty) return const [];

    _MappedText? mapped;
    final ranges = <HighlightRange>[];

    for (final b in bookmarks) {
      if (paragraphOrder != null &&
          b.paragraphOrder >= 0 &&
          b.paragraphOrder != paragraphOrder) {
        continue;
      }
      final quote = _normalizePlain(b.quoteText);
      if (quote.length < 2) continue;

      mapped ??= _normalizeWithMap(text);
      final normalized = mapped.normalized;
      int from = 0;
      while (from <= normalized.length - quote.length) {
        final idx = normalized.indexOf(quote, from);
        if (idx < 0) break;
        final start = mapped.starts[idx];
        final end = mapped.ends[idx + quote.length - 1];
        if (end > start) {
          ranges.add(
            HighlightRange(
              start: start,
              end: end,
              color: Color(b.colorHex).withOpacity(opacity),
            ),
          );
        }
        from = idx + quote.length;
      }
    }

    if (ranges.length <= 1) return ranges;
    ranges.sort((a, b) => a.start.compareTo(b.start));
    // Убираем пересечения: оставляем первый по позиции диапазон.
    final cleaned = <HighlightRange>[];
    for (final r in ranges) {
      if (cleaned.isNotEmpty && r.start < cleaned.last.end) continue;
      cleaned.add(r);
    }
    return cleaned;
  }

  /// Добавляет приоритетный диапазон (например, озвучиваемое предложение),
  /// убирая пересекающиеся с ним обычные диапазоны.
  static List<HighlightRange> mergeWithPriority(
    List<HighlightRange> base,
    HighlightRange? priority,
  ) {
    if (priority == null) return base;
    final result = <HighlightRange>[priority];
    for (final r in base) {
      if (r.end <= priority.start || r.start >= priority.end) {
        final overlaps = result.any(
          (e) => e.start < r.end && r.start < e.end,
        );
        if (!overlaps) result.add(r);
      }
    }
    result.sort((a, b) => a.start.compareTo(b.start));
    return result;
  }

  /// Возвращает цвет подсветки, если диапазон [start, end) попадает
  /// в один из сохранённых диапазонов.
  static Color? colorAt(List<HighlightRange> ranges, int start, int end) {
    for (final r in ranges) {
      if (r.end <= start) continue;
      if (r.start >= end) break;
      return r.color;
    }
    return null;
  }

  /// Строит spans для обычного (не интерактивного) текста с подсветкой.
  static List<InlineSpan> buildSpans(
    String text,
    List<HighlightRange> ranges,
  ) {
    if (text.isEmpty) return const [];
    if (ranges.isEmpty) return [TextSpan(text: text)];

    final spans = <InlineSpan>[];
    int cursor = 0;
    for (final r in ranges) {
      final start = r.start.clamp(0, text.length);
      final end = r.end.clamp(0, text.length);
      if (end <= cursor || end <= start) continue;
      if (start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, start)));
      }
      final from = start < cursor ? cursor : start;
      spans.add(
        TextSpan(
          text: text.substring(from, end),
          style: TextStyle(backgroundColor: r.color),
        ),
      );
      cursor = end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return spans;
  }
}
