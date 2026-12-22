import 'package:flutter_test/flutter_test.dart';
import 'package:book_translator/utils/text_sentences.dart';

void main() {
  test('разбивает текст на предложения с точными диапазонами', () {
    const text = 'Привет, мир! Как дела? Всё хорошо.';
    final ranges = splitSentences(text);
    expect(ranges, hasLength(3));
    expect(text.substring(ranges[0].start, ranges[0].end), 'Привет, мир!');
    expect(text.substring(ranges[1].start, ranges[1].end), 'Как дела?');
    expect(text.substring(ranges[2].start, ranges[2].end), 'Всё хорошо.');
  });

  test('не рвёт десятичные дроби и инициалы без пробела', () {
    const text = 'Цена 3.14 рубля. Осталось 2 шт.';
    final ranges = splitSentences(text);
    expect(ranges, hasLength(2));
    expect(
      text.substring(ranges[0].start, ranges[0].end),
      'Цена 3.14 рубля.',
    );
    expect(
      text.substring(ranges[1].start, ranges[1].end),
      'Осталось 2 шт.',
    );
  });

  test('учитывает кавычки после знака и переносы строк', () {
    const text = 'Он сказал: «Привет!»\nОна ответила: «Пока…»';
    final ranges = splitSentences(text);
    expect(ranges, hasLength(2));
    expect(text.substring(ranges[0].start, ranges[0].end), 'Он сказал: «Привет!»');
    expect(
      text.substring(ranges[1].start, ranges[1].end),
      'Она ответила: «Пока…»',
    );
  });

  test('пустой и пунктуационный текст', () {
    expect(splitSentences(''), isEmpty);
    expect(splitSentences('   \n  '), isEmpty);
    final r = splitSentences('...');
    expect(r, isEmpty);
    expect(splitSentences('Слово без точки'), hasLength(1));
  });
}
