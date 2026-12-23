import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:xml/xml.dart';

/// Один распознанный фрагмент текста (координаты нормализованы 0..1).
class TesseractTextBlock {
  final double left;
  final double top;
  final double right;
  final double bottom;
  final String text;

  const TesseractTextBlock({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    required this.text,
  });
}

/// Tesseract OCR (tesseract_ocr / Tesseract4Android) с русской моделью.
/// Модель `rus.traineddata` (~4 МБ, tessdata_fast) скачивается по требованию
/// в `<docs>/tessdata/` и передаётся движку через `tessDataPath`.
class TesseractOcrService {
  TesseractOcrService._();
  static final TesseractOcrService instance = TesseractOcrService._();

  static const _modelUrl =
      'https://raw.githubusercontent.com/tesseract-ocr/tessdata_fast/main/rus.traineddata';
  static const _channel = MethodChannel('tesseract_ocr');
  static const _minModelBytes = 1000000;

  Future<Directory> _tessDir() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'tessdata'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> _modelFile() async {
    final dir = await _tessDir();
    return File(p.join(dir.path, 'rus.traineddata'));
  }

  Future<bool> isRussianModelInstalled() async {
    try {
      final f = await _modelFile();
      return await f.exists() && await f.length() > _minModelBytes;
    } catch (_) {
      return false;
    }
  }

  Future<void> deleteRussianModel() async {
    try {
      final f = await _modelFile();
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  Future<void> downloadRussianModel({
    void Function(double progress)? onProgress,
  }) async {
    if (await isRussianModelInstalled()) return;
    final dir = await _tessDir();
    final file = File(p.join(dir.path, 'rus.traineddata'));
    final tmp = File('${file.path}.part');
    final client = http.Client();
    IOSink? sink;
    try {
      final req = http.Request('GET', Uri.parse(_modelUrl));
      final resp = await client.send(req);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception('HTTP ${resp.statusCode} при загрузке модели OCR');
      }
      final total = resp.contentLength ?? 0;
      var received = 0;
      sink = tmp.openWrite();
      await for (final chunk in resp.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) onProgress?.call((received / total).clamp(0.0, 1.0));
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (await tmp.length() < _minModelBytes) {
        throw Exception('Файл модели OCR скачался не полностью');
      }
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
      onProgress?.call(1.0);
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      client.close();
    }
  }

  /// Распознаёт текст на изображении (hOCR → блоки с координатами).
  Future<List<TesseractTextBlock>> recognize(
    String imagePath, {
    required int imageWidth,
    required int imageHeight,
    void Function(String status)? onStatus,
  }) async {
    if (imageWidth <= 0 || imageHeight <= 0) return const [];
    if (!await isRussianModelInstalled()) {
      onStatus?.call('Загрузка русской модели OCR...');
      await downloadRussianModel(
        onProgress: (p) =>
            onStatus?.call('Загрузка русской модели OCR... ${(p * 100).round()}%'),
      );
    }
    final dir = await _tessDir();
    final hocr = await _channel.invokeMethod<String>('extractHocr', {
      'imagePath': imagePath,
      'tessData': dir.path,
      'language': 'rus',
      'engine': 'tesseract',
    });
    if (hocr == null || hocr.trim().isEmpty) return const [];
    return _parseHocr(hocr, imageWidth, imageHeight);
  }

  List<TesseractTextBlock> _parseHocr(
    String hocr,
    int imgW,
    int imgH,
  ) {
    final lines = <_HocrLine>[];
    try {
      final doc = XmlDocument.parse(hocr);
      for (final el in doc.descendantElements) {
        final cls = el.getAttribute('class') ?? '';
        if (!cls.split(RegExp(r'\s+')).contains('ocr_line')) continue;
        final box = _parseBbox(el.getAttribute('title') ?? '');
        if (box == null) continue;
        final words = <String>[];
        for (final w in el.descendantElements) {
          final wcls = w.getAttribute('class') ?? '';
          if (!wcls.split(RegExp(r'\s+')).contains('ocrx_word')) continue;
          final t = w.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
          if (t.isNotEmpty) words.add(t);
        }
        final text = words.isNotEmpty
            ? words.join(' ')
            : el.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (text.isEmpty) continue;
        lines.add(_HocrLine(box, text));
      }
    } catch (_) {
      // Fallback: грубый разбор регулярками.
      final lineRe = RegExp(
        r"""<span[^>]*class=['"][^'"]*ocr_line[^'"]*['"][^>]*title=['"]bbox\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)['"][^>]*>(.*?)</span>""",
        dotAll: true,
      );
      for (final m in lineRe.allMatches(hocr)) {
        final text = m
            .group(5)!
            .replaceAll(RegExp(r'<[^>]+>'), ' ')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        if (text.isEmpty) continue;
        lines.add(
          _HocrLine(
            _Bbox(
              double.tryParse(m.group(1)!) ?? 0,
              double.tryParse(m.group(2)!) ?? 0,
              double.tryParse(m.group(3)!) ?? 0,
              double.tryParse(m.group(4)!) ?? 0,
            ),
            text,
          ),
        );
      }
    }
    if (lines.isEmpty) return const [];

    // Группируем близкие строки (один пузырь/реплика) в один блок.
    lines.sort((a, b) => a.box.top.compareTo(b.box.top));
    final groups = <List<_HocrLine>>[];
    for (final line in lines) {
      List<_HocrLine>? target;
      for (final g in groups) {
        final last = g.last;
        final h = (last.box.bottom - last.box.top).abs().clamp(1.0, 10000.0);
        final gap = line.box.top - last.box.bottom;
        final overlapLeft = line.box.left < last.box.right;
        final overlapRight = line.box.right > last.box.left;
        if (gap >= -h * 0.6 && gap <= h * 1.4 && overlapLeft && overlapRight) {
          target = g;
          break;
        }
      }
      if (target != null) {
        target.add(line);
      } else {
        groups.add([line]);
      }
    }

    final blocks = <TesseractTextBlock>[];
    for (final g in groups) {
      var l = double.infinity;
      var t = double.infinity;
      var r = -double.infinity;
      var b = -double.infinity;
      final parts = <String>[];
      for (final line in g) {
        l = l < line.box.left ? l : line.box.left;
        t = t < line.box.top ? t : line.box.top;
        r = r > line.box.right ? r : line.box.right;
        b = b > line.box.bottom ? b : line.box.bottom;
        parts.add(line.text);
      }
      final text = parts.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.length < 2) continue;
      // Небольшой отступ, чтобы перекрыть исходные буквы.
      final padX = (r - l) * 0.05 + 2;
      final padY = (b - t) * 0.08 + 2;
      final nl = ((l - padX) / imgW).clamp(0.0, 1.0);
      final nt = ((t - padY) / imgH).clamp(0.0, 1.0);
      final nr = ((r + padX) / imgW).clamp(0.0, 1.0);
      final nb = ((b + padY) / imgH).clamp(0.0, 1.0);
      if (nr - nl < 0.01 || nb - nt < 0.005) continue;
      blocks.add(
        TesseractTextBlock(
          left: nl,
          top: nt,
          right: nr,
          bottom: nb,
          text: text,
        ),
      );
    }
    return blocks;
  }

  static _Bbox? _parseBbox(String title) {
    final m = RegExp(r'bbox\s+(-?\d+)\s+(-?\d+)\s+(-?\d+)\s+(-?\d+)')
        .firstMatch(title);
    if (m == null) return null;
    return _Bbox(
      double.tryParse(m.group(1)!) ?? 0,
      double.tryParse(m.group(2)!) ?? 0,
      double.tryParse(m.group(3)!) ?? 0,
      double.tryParse(m.group(4)!) ?? 0,
    );
  }
}

class _Bbox {
  final double left;
  final double top;
  final double right;
  final double bottom;
  const _Bbox(this.left, this.top, this.right, this.bottom);
}

class _HocrLine {
  final _Bbox box;
  final String text;
  const _HocrLine(this.box, this.text);
}
