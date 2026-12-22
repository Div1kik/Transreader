import 'package:flutter_test/flutter_test.dart';
import 'package:book_translator/models/book_models.dart';
import 'package:book_translator/models/comic_models.dart';

void main() {
  test('ComicTextRegion: сериализация и обратное чтение', () {
    const regions = [
      ComicTextRegion(
        left: 0.1,
        top: 0.2,
        right: 0.5,
        bottom: 0.35,
        sourceText: 'Hello!',
        translatedText: 'Привет!',
        bgColor: 0xFFFFFFFF,
        textColor: 0xFF111111,
      ),
      ComicTextRegion(
        left: 0.6,
        top: 0.7,
        right: 0.9,
        bottom: 0.8,
        sourceText: 'Bye',
        translatedText: '',
        bgColor: 0xFF202020,
        textColor: 0xFFFFFFFF,
      ),
    ];
    final json = ComicTextRegion.encodeList(regions);
    final decoded = ComicTextRegion.decodeList(json);
    expect(decoded, hasLength(2));
    expect(decoded[0].sourceText, 'Hello!');
    expect(decoded[0].translatedText, 'Привет!');
    expect(decoded[0].hasTranslation, isTrue);
    expect(decoded[0].width, closeTo(0.4, 1e-9));
    expect(decoded[0].height, closeTo(0.15, 1e-9));
    expect(decoded[1].hasTranslation, isFalse);
    expect(decoded[1].bgColor, 0xFF202020);
  });

  test('ComicTextRegion: повреждённый JSON не роняет приложение', () {
    expect(ComicTextRegion.decodeList(''), isEmpty);
    expect(ComicTextRegion.decodeList('not json'), isEmpty);
    expect(ComicTextRegion.decodeList('{"a":1}'), isEmpty);
  });

  test('Book: прогресс и признак комикса по страницам', () {
    const comic = Book(
      id: 'c1',
      title: 'Манга',
      format: 'CBZ',
      totalChapters: 2,
      totalPages: 200,
      lastPageIndex: 49,
    );
    expect(comic.isComic, isTrue);
    expect(comic.readingProgressPercent, closeTo(0.25, 1e-9));

    const textBook = Book(
      id: 'b1',
      title: 'Книга',
      format: 'FB2',
      totalChapters: 10,
      lastChapterIndex: 4,
    );
    expect(textBook.isComic, isFalse);
    expect(textBook.readingProgressPercent, closeTo(0.5, 1e-9));
  });

  test('ComicPage: карта и обратно', () {
    const page = ComicPage(
      id: 3,
      bookId: 'c1',
      chapterIndex: 1,
      pageIndex: 12,
      imagePath: '/tmp/p.jpg',
      width: 800,
      height: 1200,
      regionsJson: '[]',
    );
    final restored = ComicPage.fromMap(page.toMap());
    expect(restored.id, 3);
    expect(restored.chapterIndex, 1);
    expect(restored.pageIndex, 12);
    expect(restored.width, 800);
    expect(restored.height, 1200);
    expect(restored.isTranslated, isFalse);
  });

  test('ComicQueueJob: карта и обратно', () {
    const job = ComicQueueJob(
      id: 7,
      bookId: 'c1',
      pageId: 42,
      pageIndex: 5,
      chapterIndex: 2,
      status: 'error',
      error: 'timeout',
      attempts: 2,
      targetLanguage: 'Russian',
      ocrScript: 'Японский',
      label: 'Перевод тома',
      createdAt: 100,
      updatedAt: 200,
    );
    final restored = ComicQueueJob.fromMap(job.toMap());
    expect(restored.id, 7);
    expect(restored.bookId, 'c1');
    expect(restored.pageId, 42);
    expect(restored.chapterIndex, 2);
    expect(restored.isError, isTrue);
    expect(restored.isPending, isFalse);
    expect(restored.error, 'timeout');
    expect(restored.attempts, 2);
    expect(restored.ocrScript, 'Японский');
    expect(restored.label, 'Перевод тома');
  });
}
