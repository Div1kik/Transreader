import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

import '../models/comic_models.dart';
import 'tesseract_ocr_service.dart';
import 'translator_service.dart';

/// Распознаёт текст на странице комикса (ML Kit OCR) и переводит его
/// через выбранный движок (ИИ-провайдер или офлайн ML Kit).
class ComicPageTranslator {
  ComicPageTranslator._();
  static final ComicPageTranslator instance = ComicPageTranslator._();

  static const Map<String, TextRecognitionScript> scriptLabels = {
    'Латиница (EN, EU)': TextRecognitionScript.latin,
    'Японский': TextRecognitionScript.japanese,
    'Китайский': TextRecognitionScript.chinese,
    'Корейский': TextRecognitionScript.korean,
    'Devanagiri': TextRecognitionScript.devanagiri,
  };

  /// Специальный режим OCR: Tesseract с русской моделью (ML Kit не умеет
  /// кириллицу). Модель скачивается по требованию.
  static const String tesseractRussianLabel = 'Русский (Tesseract OCR)';

  static List<String> get ocrOptions => [
        ...scriptLabels.keys,
        tesseractRussianLabel,
      ];

  static TextRecognitionScript resolveScript(String label) =>
      scriptLabels[label] ?? TextRecognitionScript.latin;

  static bool isTesseractLabel(String? label) =>
      label == tesseractRussianLabel;

  Future<List<ComicTextRegion>> processPage({
    required ComicPage page,
    required TranslatorService translator,
    required String targetLanguage,
    TextRecognitionScript script = TextRecognitionScript.latin,
    String? scriptLabel,
    void Function(String status)? onStatus,
  }) async {
    if (page.imagePath.isEmpty || !File(page.imagePath).existsSync()) {
      throw Exception('Файл страницы не найден на устройстве');
    }

    int imgW = page.width;
    int imgH = page.height;
    _RgbaImage? rgba;
    if (imgW <= 0 || imgH <= 0) {
      final decoded = await _decodeImage(page.imagePath, 360);
      if (decoded != null) {
        imgW = decoded.originalWidth;
        imgH = decoded.originalHeight;
        rgba = decoded;
      }
    }

    final rawRegions = <({
      double left,
      double top,
      double right,
      double bottom,
      String text,
    })>[];

    if (isTesseractLabel(scriptLabel)) {
      onStatus?.call('Распознаём текст (Tesseract OCR)...');
      if (imgW <= 0 || imgH <= 0) {
        throw Exception('Не удалось определить размер страницы');
      }
      final blocks = await TesseractOcrService.instance.recognize(
        page.imagePath,
        imageWidth: imgW,
        imageHeight: imgH,
        onStatus: onStatus,
      );
      for (final b in blocks) {
        final text = b.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (text.length < 2) continue;
        if (!_looksLikeRealText(text)) continue;
        if (b.right - b.left < 0.01 || b.bottom - b.top < 0.005) continue;
        rawRegions.add((
          left: b.left.clamp(0.0, 1.0),
          top: b.top.clamp(0.0, 1.0),
          right: b.right.clamp(0.0, 1.0),
          bottom: b.bottom.clamp(0.0, 1.0),
          text: text,
        ));
      }
    } else {
      onStatus?.call('Распознаём текст на странице...');
      final recognizer = TextRecognizer(script: script);
      final recognized = await recognizer.processImage(
        InputImage.fromFilePath(page.imagePath),
      );
      for (final block in recognized.blocks) {
        final text = block.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (text.length < 2) continue;
        // Отсеиваем «мусор» OCR (например, кириллицу, прочитанную латинской
        // моделью): такие блоки только портили бы страницу квадратами.
        if (!_looksLikeRealText(text)) continue;
        final rect = block.boundingBox;
        if (rect.width <= 0 || rect.height <= 0) continue;
        if (imgW <= 0 || imgH <= 0) continue;
        // Делаем прямоугольник чуть больше, чтобы перекрыть исходные буквы.
        final padX = rect.width * 0.04 + 2;
        final padY = rect.height * 0.06 + 2;
        final l = ((rect.left - padX) / imgW).clamp(0.0, 1.0);
        final t = ((rect.top - padY) / imgH).clamp(0.0, 1.0);
        final r = ((rect.right + padX) / imgW).clamp(0.0, 1.0);
        final b = ((rect.bottom + padY) / imgH).clamp(0.0, 1.0);
        if (r - l < 0.01 || b - t < 0.005) continue;
        rawRegions.add((left: l, top: t, right: r, bottom: b, text: text));
      }
      await recognizer.close();
    }

    if (rawRegions.isEmpty) {
      onStatus?.call('Текст на странице не найден');
      return const [];
    }

    final targetIsRussian =
        targetLanguage.toLowerCase().contains('russian') ||
            targetLanguage.toLowerCase().contains('рус');
    final toTranslateIndexes = <int>[];
    final translations = List<String?>.filled(rawRegions.length, null);
    for (int i = 0; i < rawRegions.length; i++) {
      final text = rawRegions[i].text;
      if (targetIsRussian && _isMostlyCyrillic(text)) {
        // Текст уже на русском — не гоняем его через переводчик.
        translations[i] = text;
      } else {
        toTranslateIndexes.add(i);
      }
    }
    onStatus?.call('Переводим ${toTranslateIndexes.length} фрагм...');
    final outputs = toTranslateIndexes.isEmpty
        ? const <TranslatedParagraphOutput>[]
        : await translator.translateBatchWithAlignments(
            paragraphs: toTranslateIndexes
                .map((i) => rawRegions[i].text)
                .toList(),
            previousContext: const [],
            targetLanguage: targetLanguage,
          );
    for (int k = 0; k < toTranslateIndexes.length; k++) {
      final idx = toTranslateIndexes[k];
      translations[idx] = k < outputs.length ? outputs[k].translation.trim() : '';
    }

    final colorsSource = rgba ??
        await _decodeImage(
          page.imagePath,
          imgW > 0 && imgW < 360 ? imgW : 360,
        );

    final regions = <ComicTextRegion>[];
    for (int i = 0; i < rawRegions.length; i++) {
      final raw = rawRegions[i];
      final translated = (translations[i] ?? '').trim();
      final colors = colorsSource != null
          ? _sampleColors(
              colorsSource.rgba,
              colorsSource.width,
              colorsSource.height,
              raw.left,
              raw.top,
              raw.right,
              raw.bottom,
            )
          : (bg: 0xFFFFFFFF, fg: 0xFF111111);
      regions.add(
        ComicTextRegion(
          left: raw.left,
          top: raw.top,
          right: raw.right,
          bottom: raw.bottom,
          sourceText: raw.text,
          translatedText: translated,
          bgColor: colors.bg,
          textColor: colors.fg,
        ),
      );
    }
    onStatus?.call('Готово');
    return regions;
  }

  Future<_RgbaImage?> _decodeImage(String path, int targetWidth) async {
    try {
      final bytes = await File(path).readAsBytes();
      int originalWidth = 0;
      int originalHeight = 0;
      try {
        final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        final descriptor = await ui.ImageDescriptor.encoded(buffer);
        originalWidth = descriptor.width;
        originalHeight = descriptor.height;
        descriptor.dispose();
        buffer.dispose();
      } catch (_) {}
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: targetWidth,
      );
      final frame = await codec.getNextFrame();
      final image = frame.image;
      final byteData = await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      final w = image.width;
      final h = image.height;
      image.dispose();
      codec.dispose();
      if (byteData == null) return null;
      return _RgbaImage(
        width: w,
        height: h,
        rgba: byteData.buffer.asUint8List(),
        originalWidth: originalWidth > 0 ? originalWidth : w,
        originalHeight: originalHeight > 0 ? originalHeight : h,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _isMostlyCyrillic(String text) {
    var letters = 0;
    var cyr = 0;
    for (final rune in text.runes) {
      final ch = String.fromCharCode(rune);
      if (!RegExp(r'[\p{L}]', unicode: true).hasMatch(ch)) continue;
      letters++;
      if (rune >= 0x0400 && rune <= 0x04FF) cyr++;
    }
    return letters > 0 && cyr / letters >= 0.6;
  }

  static bool _looksLikeRealText(String text) {
    final trimmed = text.trim();
    if (trimmed.length < 2) return false;
    var letters = 0;
    var total = 0;
    for (final rune in trimmed.runes) {
      final ch = String.fromCharCode(rune);
      if (RegExp(r'\s').hasMatch(ch)) continue;
      total++;
      if (RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(ch)) letters++;
    }
    if (total == 0 || letters / total < 0.6) return false;
    final tokens = trimmed.split(RegExp(r'\s+'));
    var letterTokens = 0;
    var goodTokens = 0;
    var letterChars = 0;
    for (final t in tokens) {
      final clean = t.replaceAll(RegExp(r'[^\p{L}]', unicode: true), '');
      if (clean.isEmpty) continue;
      letterTokens++;
      letterChars += clean.length;
      if (clean.length >= 2) goodTokens++;
    }
    if (letterTokens == 0) return false;
    final avgLen = letterChars / letterTokens;
    final goodRatio = goodTokens / letterTokens;
    // Нормальный текст: слова в среднем от 2.2 букв, большинство — не
    // одиночные буквы (последние характерны для неверно распознанного
    // алфавита).
    return avgLen >= 2.2 && goodRatio >= 0.55;
  }

  /// Оценивает цвет фона «пузыря» по рамке вокруг текста и подбирает
  /// контрастный цвет букв.
  ({int bg, int fg}) _sampleColors(
    Uint8List rgba,
    int imgW,
    int imgH,
    double left,
    double top,
    double right,
    double bottom,
  ) {
    final x0 = (left * imgW).floor().clamp(0, imgW - 1);
    final y0 = (top * imgH).floor().clamp(0, imgH - 1);
    final x1 = (right * imgW).ceil().clamp(0, imgW - 1);
    final y1 = (bottom * imgH).ceil().clamp(0, imgH - 1);
    if (x1 <= x0 || y1 <= y0) return (bg: 0xFFFFFFFF, fg: 0xFF111111);

    final w = x1 - x0;
    final h = y1 - y0;
    // Сэмплируем внутренность области (без самой рамки, чтобы не захватить
    // контур пузыря и фон рисунка), квантуем цвета и ищем доминирующий.
    final stepX = (w / 48).ceil().clamp(1, 1000);
    final stepY = (h / 48).ceil().clamp(1, 1000);
    final buckets = <int, int>{};
    final bucketSumR = <int, int>{};
    final bucketSumG = <int, int>{};
    final bucketSumB = <int, int>{};
    var total = 0;
    for (int y = y0 + 1; y < y1; y += stepY) {
      for (int x = x0 + 1; x < x1; x += stepX) {
        final idx = (y * imgW + x) * 4;
        final r = rgba[idx];
        final g = rgba[idx + 1];
        final b = rgba[idx + 2];
        final key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
        buckets[key] = (buckets[key] ?? 0) + 1;
        bucketSumR[key] = (bucketSumR[key] ?? 0) + r;
        bucketSumG[key] = (bucketSumG[key] ?? 0) + g;
        bucketSumB[key] = (bucketSumB[key] ?? 0) + b;
        total++;
      }
    }
    if (total == 0) return (bg: 0xFFFFFFFF, fg: 0xFF111111);

    int bestKey = buckets.keys.first;
    for (final entry in buckets.entries) {
      if (entry.value > buckets[bestKey]!) bestKey = entry.key;
    }
    final cnt = buckets[bestKey]!;
    final ar = (bucketSumR[bestKey]! / cnt).round().clamp(0, 255);
    final ag = (bucketSumG[bestKey]! / cnt).round().clamp(0, 255);
    final ab = (bucketSumB[bestKey]! / cnt).round().clamp(0, 255);
    final uniformity = cnt / total;
    // Если фон пёстрый (облачко на рисунке), оставляем лёгкую прозрачность,
    // чтобы плашка не выглядела грубым квадратом.
    final alpha = uniformity >= 0.22 ? 0xFF : 0xE6;
    final bg = (alpha << 24) | (ar << 16) | (ag << 8) | ab;
    final luminance = 0.299 * ar + 0.587 * ag + 0.114 * ab;
    final fg = luminance > 140 ? 0xFF111111 : 0xFFF7F3EE;
    return (bg: bg, fg: fg);
  }
}

class _RgbaImage {
  final int width;
  final int height;
  final Uint8List rgba;
  final int originalWidth;
  final int originalHeight;

  const _RgbaImage({
    required this.width,
    required this.height,
    required this.rgba,
    required this.originalWidth,
    required this.originalHeight,
  });
}
