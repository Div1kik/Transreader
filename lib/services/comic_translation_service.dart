import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

import '../models/comic_models.dart';
import 'translator_service.dart';

/// Распознаёт текст на странице комикса (ML Kit OCR) и переводит его
/// через выбранный движок (ИИ-провайдер или офлайн ML Kit).
class ComicPageTranslator {
  ComicPageTranslator._();
  static final ComicPageTranslator instance = ComicPageTranslator._();

  static const Map<String, TextRecognitionScript> scriptLabels = {
    'Латиница (EN, RU, EU)': TextRecognitionScript.latin,
    'Японский': TextRecognitionScript.japanese,
    'Китайский': TextRecognitionScript.chinese,
    'Корейский': TextRecognitionScript.korean,
    'Devanagiri': TextRecognitionScript.devanagiri,
  };

  Future<List<ComicTextRegion>> processPage({
    required ComicPage page,
    required TranslatorService translator,
    required String targetLanguage,
    TextRecognitionScript script = TextRecognitionScript.latin,
    void Function(String status)? onStatus,
  }) async {
    if (page.imagePath.isEmpty || !File(page.imagePath).existsSync()) {
      throw Exception('Файл страницы не найден на устройстве');
    }

    onStatus?.call('Распознаём текст на странице...');
    final recognizer = TextRecognizer(script: script);
    final recognized = await recognizer.processImage(
      InputImage.fromFilePath(page.imagePath),
    );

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
    for (final block in recognized.blocks) {
      final text = block.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.length < 2) continue;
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

    if (rawRegions.isEmpty) {
      onStatus?.call('Текст на странице не найден');
      return const [];
    }

    onStatus?.call('Переводим ${rawRegions.length} фрагм...');
    final outputs = await translator.translateBatchWithAlignments(
      paragraphs: rawRegions.map((e) => e.text).toList(),
      previousContext: const [],
      targetLanguage: targetLanguage,
    );

    final colorsSource = rgba ??
        await _decodeImage(
          page.imagePath,
          imgW > 0 && imgW < 360 ? imgW : 360,
        );

    final regions = <ComicTextRegion>[];
    for (int i = 0; i < rawRegions.length; i++) {
      final raw = rawRegions[i];
      final translated =
          i < outputs.length ? outputs[i].translation.trim() : '';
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

    int r = 0, g = 0, b = 0, count = 0;
    void addPixel(int x, int y) {
      if (x < 0 || y < 0 || x >= imgW || y >= imgH) return;
      final idx = (y * imgW + x) * 4;
      r += rgba[idx];
      g += rgba[idx + 1];
      b += rgba[idx + 2];
      count++;
    }

    // Берём несколько колец внутри прямоугольника: они в основном
    // приходятся на фон пузыря, а не на сами буквы.
    final ring = (x1 - x0 < 16 || y1 - y0 < 16) ? 1 : 2;
    final stepX = ((x1 - x0) / 40).ceil().clamp(1, 1000);
    final stepY = ((y1 - y0) / 40).ceil().clamp(1, 1000);
    for (int k = 0; k < ring; k++) {
      for (int x = x0 + k; x <= x1 - k; x += stepX) {
        addPixel(x, y0 + k);
        addPixel(x, y1 - k);
      }
      for (int y = y0 + k; y <= y1 - k; y += stepY) {
        addPixel(x0 + k, y);
        addPixel(x1 - k, y);
      }
    }
    if (count == 0) return (bg: 0xFFFFFFFF, fg: 0xFF111111);

    final ar = (r / count).round().clamp(0, 255);
    final ag = (g / count).round().clamp(0, 255);
    final ab = (b / count).round().clamp(0, 255);
    final bg = 0xFF000000 | (ar << 16) | (ag << 8) | ab;
    final luminance = 0.299 * ar + 0.587 * ag + 0.114 * ab;
    final fg = luminance > 140 ? 0xFF111111 : 0xFFFFFFFF;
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
