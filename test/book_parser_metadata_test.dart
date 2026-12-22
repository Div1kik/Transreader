import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_translator/services/book_parser.dart';

void main() {
  test('FB2: автор, цикл и номер из title-info', () async {
    const fb2 = '''<?xml version="1.0" encoding="utf-8"?>
<FictionBook>
  <description>
    <title-info>
      <book-title>Меч судьбы</book-title>
      <author><first-name>Иван</first-name><last-name>Петров</last-name></author>
      <author><first-name>Анна</first-name><middle-name>Сергеевна</middle-name><last-name>Иванова</last-name></author>
      <sequence name="Хроники Севера" number="2"/>
    </title-info>
  </description>
  <body>
    <section><title><p>Глава 1</p></title><p>Текст абзаца.</p></section>
  </body>
</FictionBook>''';
    final bundle = await BookParser.parse(
      bytes: Uint8List.fromList(utf8.encode(fb2)),
      fileName: 'mech.fb2',
      bookId: 'fb2-test',
    );
    expect(bundle.book.title, 'Меч судьбы');
    expect(bundle.book.author, 'Иван Петров, Анна Сергеевна Иванова');
    expect(bundle.book.series, 'Хроники Севера');
    expect(bundle.book.seriesIndex, 2);
  });

  test('EPUB: calibre:series и series_index из OPF', () async {
    final archive = Archive();
    void add(String name, String content) {
      final bytes = utf8.encode(content);
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    add('META-INF/container.xml', '''<?xml version="1.0"?>
<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>''');
    add('OEBPS/content.opf', '''<?xml version="1.0"?>
<package>
  <metadata>
    <dc:title>Тёмная башня</dc:title>
    <dc:creator>Стивен Кинг</dc:creator>
    <meta name="calibre:series" content="Тёмная Башня"/>
    <meta name="calibre:series_index" content="3"/>
  </metadata>
  <manifest>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine><itemref idref="ch1"/></spine>
</package>''');
    add('OEBPS/ch1.xhtml', '''<html><body><h1>Глава 1</h1><p>Первый абзац.</p></body></html>''');

    final zip = ZipEncoder().encode(archive)!;
    final bundle = await BookParser.parse(
      bytes: Uint8List.fromList(zip),
      fileName: 'tower.epub',
      bookId: 'epub-test',
    );
    expect(bundle.book.title, 'Тёмная башня');
    expect(bundle.book.author, 'Стивен Кинг');
    expect(bundle.book.series, 'Тёмная Башня');
    expect(bundle.book.seriesIndex, 3);
  });
}
