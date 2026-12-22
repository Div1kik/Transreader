import 'package:flutter_test/flutter_test.dart';
import 'package:book_translator/models/book_models.dart';
import 'package:book_translator/utils/highlight_matcher.dart';

BookBookmark _bm(String quote, {int order = -1, int color = 0xFFFFD54F}) {
  return BookBookmark(
    bookId: 'b',
    chapterIndex: 0,
    chapterTitle: 'Гл',
    paragraphOrder: order,
    quoteText: quote,
    colorHex: color,
    createdAt: 0,
  );
}

void main() {
  group('HighlightMatcher', () {
    test('находит точную подстроку', () {
      const text = 'Привет, мир! Это тест.';
      final ranges = HighlightMatcher.findRanges(
        text: text,
        bookmarks: [_bm('мир!')],
      );
      expect(ranges, hasLength(1));
      expect(text.substring(ranges.first.start, ranges.first.end), 'мир!');
    });

    test('устойчив к переносам строк и регистру', () {
      const text = 'Первая строка\n  и продолжение   фразы.';
      final ranges = HighlightMatcher.findRanges(
        text: text,
        bookmarks: [_bm('строка и ПРОДОЛЖЕНИЕ')],
      );
      expect(ranges, hasLength(1));
      expect(
        text.substring(ranges.first.start, ranges.first.end),
        'строка\n  и продолжение',
      );
    });

    test('учитывает неразрывные пробелы отступа абзаца', () {
      const text = '\u00A0\u00A0\u00A0\u00A0Начало цитаты тут.';
      final ranges = HighlightMatcher.findRanges(
        text: text,
        bookmarks: [_bm('Начало цитаты')],
      );
      expect(ranges, hasLength(1));
      expect(
        text.substring(ranges.first.start, ranges.first.end),
        'Начало цитаты',
      );
    });

    test('фильтрует по номеру абзаца, если он известен', () {
      const text = 'Одинаковый текст.';
      final ranges = HighlightMatcher.findRanges(
        text: text,
        bookmarks: [_bm('Одинаковый', order: 5)],
        paragraphOrder: 2,
      );
      expect(ranges, isEmpty);
    });

    test('colorAt и buildSpans корректно покрывают диапазон', () {
      const text = 'abcdef';
      final ranges = HighlightMatcher.findRanges(
        text: text,
        bookmarks: [_bm('cd')],
      );
      expect(HighlightMatcher.colorAt(ranges, 0, 2), isNull);
      expect(HighlightMatcher.colorAt(ranges, 2, 3), isNotNull);
      expect(HighlightMatcher.colorAt(ranges, 4, 6), isNull);

      final spans = HighlightMatcher.buildSpans(text, ranges);
      final combined = spans.map((s) => (s as dynamic).text as String).join();
      expect(combined, text);
    });

    test('не падает на пустой цитате и пустом тексте', () {
      expect(
        HighlightMatcher.findRanges(text: '', bookmarks: [_bm('abc')]),
        isEmpty,
      );
      expect(
        HighlightMatcher.findRanges(text: 'abc', bookmarks: [_bm('  ')]),
        isEmpty,
      );
    });
  });
}
