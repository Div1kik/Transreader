import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:http/http.dart' as http;
import 'package:onnxruntime/onnxruntime.dart';
// Нужны типы сгенерированных FFI-биндингов для прямого чтения логитов.
// ignore: implementation_imports
import 'package:onnxruntime/src/bindings/onnxruntime_bindings_generated.dart'
    as bg;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../utils/unigram_tokenizer.dart';

/// Описание офлайн-нейромодели перевода (OPUS-MT в формате ONNX).
class NeuralModelInfo {
  final String id;
  final String sourceCode;
  final String targetCode;
  final String title;
  final String sourceLanguageName;
  final int approxBytes;

  const NeuralModelInfo({
    required this.id,
    required this.sourceCode,
    required this.targetCode,
    required this.title,
    required this.sourceLanguageName,
    required this.approxBytes,
  });

  String get approxSizeLabel {
    final mb = approxBytes / (1024 * 1024);
    return '${mb.round()} МБ';
  }
}

class _ModelFileSpec {
  final String urlPath;
  final String localName;
  final int approxBytes;

  const _ModelFileSpec(this.urlPath, this.localName, this.approxBytes);
}

class _LoadedNeuralModel {
  final NeuralModelInfo info;
  final OrtSession encoder;
  final OrtSession decoder;
  final UnigramTokenizer tokenizer;
  final int decoderStartId;
  final int eosId;
  final int padId;
  final Set<int> badWordIds;
  final String encoderOutputName;
  final OrtRunOptions _runOptions = OrtRunOptions();

  _LoadedNeuralModel({
    required this.info,
    required this.encoder,
    required this.decoder,
    required this.tokenizer,
    required this.decoderStartId,
    required this.eosId,
    required this.padId,
    required this.badWordIds,
    required this.encoderOutputName,
  });

  Future<List<OrtValue?>> _run(
    OrtSession session,
    Map<String, OrtValue> inputs,
    List<String> outputNames,
  ) async {
    final future = session.runAsync(_runOptions, inputs, outputNames);
    if (future == null) return const [];
    return future;
  }

  /// Декодирует текст с использованием KV-кэша (decoder_model_merged),
  /// чтобы на каждом шаге прогонять только один новый токен, а не всю
  /// последовательность заново. Длинные абзацы режутся на предложения
  /// в [NeuralTranslatorService.translate], поэтому здесь вход уже короткий.
  Future<String> translate(
    String text, {
    void Function(String status)? onStatus,
  }) async {
    final inputIds = tokenizer.encode(text, maxTokens: 448);
    final seqLen = inputIds.length;

    final inputTensor = OrtValueTensor.createTensorWithDataList(
      List<int>.from(inputIds),
      [1, seqLen],
    );
    final maskTensor = OrtValueTensor.createTensorWithDataList(
      List<int>.filled(seqLen, 1),
      [1, seqLen],
    );

    OrtValue? encoderHidden;
    final dummyPast = <OrtValue>[];
    final encoderPast = <OrtValue>[];
    var decoderPast = <OrtValue>[];
    try {
      onStatus?.call('Оф.ИИ: кодирование текста...');
      final encInputs = <String, OrtValue>{};
      for (final name in encoder.inputNames) {
        if (name == 'input_ids') {
          encInputs[name] = inputTensor;
        } else if (name == 'attention_mask') {
          encInputs[name] = maskTensor;
        }
      }
      final encOutputs =
          await _run(encoder, encInputs, [encoderOutputName]);
      if (encOutputs.isEmpty || encOutputs.first == null) {
        throw Exception('ONNX encoder не вернул выходной тензор');
      }
      encoderHidden = encOutputs.first!;

      if (!decoder.inputNames.contains('use_cache_branch')) {
        throw Exception(
          'Файл модели декодера устарел. Удалите модель в настройках '
          'и скачайте её заново.',
        );
      }

      final outputNames = decoder.outputNames;
      final logitsName = outputNames.firstWhere(
        (n) => n == 'logits',
        orElse: () => outputNames.isNotEmpty ? outputNames.first : 'logits',
      );
      final presentNames =
          outputNames.where((n) => n.startsWith('present.')).toList();
      final requestNames = <String>[logitsName, ...presentNames];

      final dummyByKey = <String, OrtValue>{};
      for (final name in decoder.inputNames) {
        if (!name.startsWith('past_key_values.')) continue;
        final t = OrtValueTensor.createTensorWithDataList(
          Float32List(8 * 64),
          [1, 8, 1, 64],
        );
        dummyByKey[name] = t;
        dummyPast.add(t);
      }

      final decoderCache = <String, OrtValue>{};
      final encoderCache = <String, OrtValue>{};
      final generated = <int>[];
      final maxNewTokens = (seqLen * 3 + 16).clamp(16, 256);
      int lastToken = decoderStartId;
      bool firstStep = true;
      int repeatStreak = 0;

      while (generated.length < maxNewTokens) {
        onStatus?.call(
          'Оф.ИИ: ${generated.length} из ~$maxNewTokens токенов',
        );
        final tokenTensor = OrtValueTensor.createTensorWithDataList(
          <int>[lastToken],
          [1, 1],
        );
        final useCacheTensor = OrtValueTensor.createTensorWithDataList(
          <bool>[!firstStep],
          [1],
        );
        OrtValue? logitsOut;
        List<OrtValue?> presentOuts = const [];
        try {
          final decInputs = <String, OrtValue>{};
          for (final name in decoder.inputNames) {
            if (name == 'input_ids') {
              decInputs[name] = tokenTensor;
            } else if (name == 'encoder_hidden_states') {
              decInputs[name] = encoderHidden;
            } else if (name == 'encoder_attention_mask') {
              decInputs[name] = maskTensor;
            } else if (name == 'use_cache_branch') {
              decInputs[name] = useCacheTensor;
            } else if (name.startsWith('past_key_values.')) {
              final cached = encoderCache[name] ?? decoderCache[name];
              if (firstStep) {
                decInputs[name] = dummyByKey[name]!;
              } else if (cached != null) {
                decInputs[name] = cached;
              }
            }
          }
          final decOutputs = await _run(decoder, decInputs, requestNames);
          if (decOutputs.isEmpty || decOutputs.first == null) {
            throw Exception('ONNX decoder не вернул логиты');
          }
          logitsOut = decOutputs.first;
          presentOuts = decOutputs.skip(1).toList();
        } finally {
          tokenTensor.release();
          useCacheTensor.release();
        }

        int next;
        final logitsValue = logitsOut!;
        try {
          next = _argmaxLogits(logitsValue);
        } finally {
          logitsValue.release();
        }

        if (firstStep) {
          for (final t in dummyPast) {
            try {
              t.release();
            } catch (_) {}
          }
          dummyPast.clear();
        }

        // Обновляем кэш декодера. Кросс-внимание (encoder.*) считается один
        // раз на первом шаге и дальше переиспользуется как есть; повторные
        // выходы present.*.encoder.* из закэшированной ветки невалидны.
        final newDecoderCache = <String, OrtValue>{};
        for (int i = 0; i < presentNames.length; i++) {
          if (i >= presentOuts.length) break;
          final val = presentOuts[i];
          if (val == null) continue;
          final outName = presentNames[i];
          final pastKey = outName.replaceFirst('present.', 'past_key_values.');
          if (outName.contains('.decoder.')) {
            newDecoderCache[pastKey] = val;
          } else {
            if (firstStep) {
              encoderCache[pastKey] = val;
              encoderPast.add(val);
            } else {
              try {
                val.release();
              } catch (_) {}
            }
          }
        }
        for (final old in decoderPast) {
          try {
            old.release();
          } catch (_) {}
        }
        decoderCache
          ..clear()
          ..addAll(newDecoderCache);
        decoderPast = newDecoderCache.values.toList();
        firstStep = false;

        if (next == eosId) break;
        generated.add(next);
        if (next == lastToken) {
          repeatStreak++;
          if (repeatStreak >= 8) break;
        } else {
          repeatStreak = 0;
        }
        lastToken = next;
      }

      return tokenizer.decode(generated);
    } finally {
      try {
        encoderHidden?.release();
      } catch (_) {}
      for (final t in dummyPast) {
        try {
          t.release();
        } catch (_) {}
      }
      for (final t in encoderPast) {
        try {
          t.release();
        } catch (_) {}
      }
      for (final t in decoderPast) {
        try {
          t.release();
        } catch (_) {}
      }
      inputTensor.release();
      maskTensor.release();
    }
  }

  /// Читает только последний шаг логитов (1 × seq × vocab) напрямую из
  /// памяти ONNX Runtime, не конвертируя весь тензор в Dart-список.
  int _argmaxLogits(OrtValue logitsOut) {
    final api = OrtEnv.instance.ortApiPtr;
    final valuePtr = logitsOut.ptr;

    final infoPtrPtr =
        calloc<ffi.Pointer<bg.OrtTensorTypeAndShapeInfo>>();
    ffi.Pointer<bg.OrtTensorTypeAndShapeInfo> infoPtr;
    try {
      final status = api.ref.GetTensorTypeAndShape.asFunction<
          bg.OrtStatusPtr Function(
            ffi.Pointer<bg.OrtValue>,
            ffi.Pointer<ffi.Pointer<bg.OrtTensorTypeAndShapeInfo>>,
          )>()(valuePtr, infoPtrPtr);
      _checkStatus(status, 'GetTensorTypeAndShape');
      infoPtr = infoPtrPtr.value;
    } finally {
      calloc.free(infoPtrPtr);
    }
    if (infoPtr == ffi.nullptr) {
      throw Exception('Не удалось получить форму тензора логитов');
    }

    try {
      final countPtr = calloc<ffi.Size>();
      List<int> dims;
      try {
        final status = api.ref.GetDimensionsCount.asFunction<
            bg.OrtStatusPtr Function(
              ffi.Pointer<bg.OrtTensorTypeAndShapeInfo>,
              ffi.Pointer<ffi.Size>,
            )>()(infoPtr, countPtr);
        _checkStatus(status, 'GetDimensionsCount');
        final count = countPtr.value;
        if (count <= 0) throw Exception('Пустая форма тензора логитов');
        final dimsPtr = calloc<ffi.Int64>(count);
        try {
          final status2 = api.ref.GetDimensions.asFunction<
              bg.OrtStatusPtr Function(
                ffi.Pointer<bg.OrtTensorTypeAndShapeInfo>,
                ffi.Pointer<ffi.Int64>,
                int,
              )>()(infoPtr, dimsPtr, count);
          _checkStatus(status2, 'GetDimensions');
          final view = dimsPtr.asTypedList(count);
          dims = List<int>.from(view);
        } finally {
          calloc.free(dimsPtr);
        }
      } finally {
        calloc.free(countPtr);
      }

      final vocab = dims.last;
      final steps = dims.length >= 2 ? dims[dims.length - 2] : 1;
      final offset = (steps > 0 ? steps - 1 : 0) * vocab;

      final dataPtrPtr = calloc<ffi.Pointer<ffi.Void>>();
      Float32List row;
      try {
        final status = api.ref.GetTensorMutableData.asFunction<
            bg.OrtStatusPtr Function(
              ffi.Pointer<bg.OrtValue>,
              ffi.Pointer<ffi.Pointer<ffi.Void>>,
            )>()(valuePtr, dataPtrPtr);
        _checkStatus(status, 'GetTensorMutableData');
        final base = dataPtrPtr.value.cast<ffi.Float>();
        final lastRow = base + offset;
        row = Float32List.fromList(lastRow.asTypedList(vocab));
      } finally {
        calloc.free(dataPtrPtr);
      }

      int bestId = 0;
      double best = double.negativeInfinity;
      for (int i = 0; i < row.length; i++) {
        if (badWordIds.contains(i)) continue;
        if (i == padId) continue;
        final v = row[i];
        if (v > best) {
          best = v;
          bestId = i;
        }
      }
      return bestId;
    } finally {
      api.ref.ReleaseTensorTypeAndShapeInfo.asFunction<
              void Function(ffi.Pointer<bg.OrtTensorTypeAndShapeInfo>)>()(
          infoPtr);
    }
  }

  void _checkStatus(bg.OrtStatusPtr status, String where) {
    if (status == ffi.nullptr) return;
    try {
      OrtStatus.checkOrtStatus(status);
    } catch (e) {
      throw Exception('ONNX Runtime ($where): $e');
    }
  }

  void dispose() {
    try {
      encoder.release();
    } catch (_) {}
    try {
      decoder.release();
    } catch (_) {}
  }
}

/// Сервис офлайн-нейроперевода на MarianMT (OPUS-MT) через ONNX Runtime.
class NeuralTranslatorService {
  NeuralTranslatorService._();
  static final NeuralTranslatorService instance = NeuralTranslatorService._();

  static const String _hfBase = 'https://huggingface.co';

  static const List<NeuralModelInfo> models = [
    NeuralModelInfo(
      id: 'opus-mt-en-ru',
      sourceCode: 'en',
      targetCode: 'ru',
      title: 'Английский → Русский',
      sourceLanguageName: 'English',
      approxBytes: 51628446 + 58931576 + 7200000,
    ),
    NeuralModelInfo(
      id: 'opus-mt-ru-en',
      sourceCode: 'ru',
      targetCode: 'en',
      title: 'Русский → Английский',
      sourceLanguageName: 'Russian',
      approxBytes: 51628446 + 58931576 + 7200000,
    ),
  ];

  static const Map<String, String> _repos = {
    'opus-mt-en-ru': 'Xenova/opus-mt-en-ru',
    'opus-mt-ru-en': 'Xenova/opus-mt-ru-en',
  };

  static const List<_ModelFileSpec> _files = [
    _ModelFileSpec(
      'onnx/encoder_model_quantized.onnx',
      'encoder_model.onnx',
      51628446,
    ),
    _ModelFileSpec(
      'onnx/decoder_model_merged_quantized.onnx',
      'decoder_model_merged.onnx',
      58931576,
    ),
    _ModelFileSpec('tokenizer.json', 'tokenizer.json', 7200000),
    _ModelFileSpec('generation_config.json', 'generation_config.json', 400),
  ];

  final Map<String, _LoadedNeuralModel> _loaded = {};
  bool _envInited = false;

  NeuralModelInfo? modelById(String id) {
    for (final m in models) {
      if (m.id == id) return m;
    }
    return null;
  }

  /// Поддерживает ли нейродвижок такую пару (сейчас EN↔RU).
  NeuralModelInfo? modelForText({
    required String text,
    required String targetLanguage,
  }) {
    final src = _detectSourceCode(text);
    final tgt = _normalizeTarget(targetLanguage);
    if (src == null || tgt == null || src == tgt) return null;
    for (final m in models) {
      if (m.sourceCode == src && m.targetCode == tgt) return m;
    }
    return null;
  }

  String? _normalizeTarget(String targetLanguage) {
    final lower = targetLanguage.toLowerCase();
    if (lower.contains('russian') || lower.contains('рус')) return 'ru';
    if (lower.contains('english') || lower.contains('англ')) return 'en';
    return null;
  }

  String? _detectSourceCode(String text) {
    final hasCyrillic = RegExp(r'[а-яА-ЯёЁ]').hasMatch(text);
    if (hasCyrillic) return 'ru';
    final hasLatin = RegExp(r'[A-Za-z]').hasMatch(text);
    if (hasLatin) return 'en';
    return null;
  }

  Future<Directory> _modelDir(String id) async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory(p.join(docs.path, 'neural_models', id));
  }

  Future<bool> isInstalled(String id) async {
    try {
      final dir = await _modelDir(id);
      for (final f in _files) {
        final file = File(p.join(dir.path, f.localName));
        if (!await file.exists()) return false;
        if (await file.length() < 32) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<int> installedSizeBytes(String id) async {
    try {
      final dir = await _modelDir(id);
      if (!await dir.exists()) return 0;
      int total = 0;
      await for (final entity in dir.list()) {
        if (entity is File) total += await entity.length();
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Скачивает файлы модели с HuggingFace. [onProgress] получает долю 0..1
  /// и имя текущего файла.
  Future<void> downloadModel(
    String id, {
    void Function(double progress, String label)? onProgress,
  }) async {
    final repo = _repos[id];
    if (repo == null) throw Exception('Неизвестная модель: $id');
    final dir = await _modelDir(id);
    await dir.create(recursive: true);
    final totalBytes = _files.fold<int>(0, (a, f) => a + f.approxBytes);
    int doneBytes = 0;
    final client = http.Client();
    try {
      for (final spec in _files) {
        final target = File(p.join(dir.path, spec.localName));
        if (await target.exists()) {
          final len = await target.length();
          if (len > 32) {
            doneBytes += spec.approxBytes;
            onProgress?.call(
              (doneBytes / totalBytes).clamp(0.0, 1.0),
              '${spec.localName} (уже скачан)',
            );
            continue;
          }
        }
        final url =
            '$_hfBase/$repo/resolve/main/${spec.urlPath}?download=true';
        final request = http.Request('GET', Uri.parse(url));
        request.headers['User-Agent'] = 'TransReader/1.0';
        final response = await client.send(request);
        if (response.statusCode != 200) {
          throw Exception(
            'Не удалось скачать ${spec.localName}: HTTP ${response.statusCode}. '
            'Проверьте интернет (HuggingFace может быть недоступен без VPN).',
          );
        }
        final tmp = File('${target.path}.part');
        if (await tmp.exists()) await tmp.delete();
        final sink = tmp.openWrite();
        int received = 0;
        try {
          await for (final chunk in response.stream) {
            sink.add(chunk);
            received += chunk.length;
            final frac =
                ((doneBytes + received) / totalBytes).clamp(0.0, 1.0);
            onProgress?.call(frac, spec.localName);
          }
          await sink.flush();
          await sink.close();
        } catch (_) {
          try {
            await sink.close();
          } catch (_) {}
          if (await tmp.exists()) {
            try {
              await tmp.delete();
            } catch (_) {}
          }
          rethrow;
        }
        if (received < 32) {
          try {
            await tmp.delete();
          } catch (_) {}
          throw Exception('Файл ${spec.localName} скачался пустым');
        }
        if (await target.exists()) await target.delete();
        await tmp.rename(target.path);
        doneBytes += spec.approxBytes;
      }
      onProgress?.call(1.0, 'Готово');
      // Удаляем старый декодер без KV-кэша (decoder_model.onnx), чтобы
      // не занимать лишние ~56 МБ после обновления модели.
      final legacyDecoder = File(p.join(dir.path, 'decoder_model.onnx'));
      if (await legacyDecoder.exists()) {
        try {
          await legacyDecoder.delete();
        } catch (_) {}
      }
      // Проверяем, что токенизатор корректно читается.
      final tokenizerFile = File(p.join(dir.path, 'tokenizer.json'));
      final json =
          jsonDecode(await tokenizerFile.readAsString()) as Map<String, dynamic>;
      UnigramTokenizer.fromTokenizerJson(json);
    } finally {
      client.close();
    }
  }

  Future<void> deleteModel(String id) async {
    final loaded = _loaded.remove(id);
    loaded?.dispose();
    final dir = await _modelDir(id);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  Future<_LoadedNeuralModel> _getLoaded(NeuralModelInfo info) async {
    final cached = _loaded[info.id];
    if (cached != null) return cached;

    final dir = await _modelDir(info.id);
    final tokenizerFile = File(p.join(dir.path, 'tokenizer.json'));
    final decoderFile = File(p.join(dir.path, 'decoder_model_merged.onnx'));
    if (!await tokenizerFile.exists() || !await decoderFile.exists()) {
      throw Exception(
        'Нейромодель «${info.title}» не скачана или устарела. Откройте Настройки → Офлайн-нейроперевод и скачайте модель.',
      );
    }
    final tokJson =
        jsonDecode(await tokenizerFile.readAsString()) as Map<String, dynamic>;
    final tokenizer = UnigramTokenizer.fromTokenizerJson(tokJson);

    int decoderStartId = tokenizer.padId;
    int eosId = tokenizer.eosId;
    final badWords = <int>{tokenizer.padId};
    final genFile = File(p.join(dir.path, 'generation_config.json'));
    if (await genFile.exists()) {
      try {
        final gc =
            jsonDecode(await genFile.readAsString()) as Map<String, dynamic>;
        if (gc['decoder_start_token_id'] is num) {
          decoderStartId = (gc['decoder_start_token_id'] as num).toInt();
        }
        if (gc['pad_token_id'] is num) {
          badWords.add((gc['pad_token_id'] as num).toInt());
        }
        if (gc['eos_token_id'] is num) {
          eosId = (gc['eos_token_id'] as num).toInt();
        } else if (gc['eos_token_id'] is List &&
            (gc['eos_token_id'] as List).isNotEmpty) {
          final first = (gc['eos_token_id'] as List).first;
          if (first is num) eosId = first.toInt();
        }
        final bw = gc['bad_words_ids'];
        if (bw is List) {
          for (final entry in bw) {
            if (entry is List && entry.isNotEmpty && entry.first is num) {
              badWords.add((entry.first as num).toInt());
            }
          }
        }
      } catch (_) {}
    }

    if (!_envInited) {
      OrtEnv.instance.init();
      _envInited = true;
    }
    final options = OrtSessionOptions();
    final encoder = OrtSession.fromFile(
      File(p.join(dir.path, 'encoder_model.onnx')),
      options,
    );
    final decoder = OrtSession.fromFile(decoderFile, options);
    final loaded = _LoadedNeuralModel(
      info: info,
      encoder: encoder,
      decoder: decoder,
      tokenizer: tokenizer,
      decoderStartId: decoderStartId,
      eosId: eosId,
      padId: tokenizer.padId,
      badWordIds: badWords,
      encoderOutputName: encoder.outputNames.isNotEmpty
          ? encoder.outputNames.first
          : 'last_hidden_state',
    );
    _loaded[info.id] = loaded;
    return loaded;
  }

  /// Переводит один фрагмент текста выбранной моделью.
  Future<String> translate({
    required String modelId,
    required String text,
    void Function(String status)? onStatus,
  }) async {
    final info = modelById(modelId);
    if (info == null) throw Exception('Неизвестная нейромодель: $modelId');
    if (text.trim().isEmpty) return '';
    if (!await isInstalled(modelId)) {
      throw Exception(
        'Нейромодель «${info.title}» не скачана. Откройте Настройки → Офлайн-нейроперевод.',
      );
    }
    final loaded = await _getLoaded(info);
    final chunks = _splitIntoChunks(text.trim());
    if (chunks.length == 1) {
      return loaded.translate(chunks.first, onStatus: onStatus);
    }
    final parts = <String>[];
    for (int i = 0; i < chunks.length; i++) {
      onStatus?.call('Оф.ИИ: фрагмент ${i + 1}/${chunks.length}');
      final part = await loaded.translate(chunks[i], onStatus: onStatus);
      final trimmed = part.trim();
      if (trimmed.isNotEmpty) parts.add(trimmed);
    }
    return parts.join(' ');
  }

  /// Режет длинный абзац на предложения/фрагменты до ~240 символов.
  /// MarianMT обучен на уровне предложений, а короткий вход заметно
  /// сокращает число шагов декодера и время перевода на телефоне.
  static List<String> _splitIntoChunks(String text, {int maxChars = 240}) {
    final clean = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.length <= maxChars) return [clean];

    final sentenceRe =
        RegExp(r'[^.!?…]+[.!?…]+["»”’)\]]*\s*|[^.!?…]+$');
    final sentences = sentenceRe
        .allMatches(clean)
        .map((m) => m.group(0)!.trim())
        .where((s) => s.isNotEmpty)
        .toList();

    final chunks = <String>[];
    final buffer = StringBuffer();

    void flush() {
      final s = buffer.toString().trim();
      if (s.isNotEmpty) chunks.add(s);
      buffer.clear();
    }

    for (final sentence in sentences) {
      if (sentence.length > maxChars) {
        flush();
        var rest = sentence;
        while (rest.length > maxChars) {
          int cut = rest.lastIndexOf(RegExp(r'[,;:]'), maxChars);
          if (cut < 80) cut = rest.lastIndexOf(' ', maxChars);
          if (cut < 80) cut = maxChars - 1;
          chunks.add(rest.substring(0, cut + 1).trim());
          rest = rest.substring(cut + 1).trim();
        }
        if (rest.isNotEmpty) buffer.write(rest);
        continue;
      }
      if (buffer.isNotEmpty && buffer.length + 1 + sentence.length > maxChars) {
        flush();
      }
      if (buffer.isNotEmpty) buffer.write(' ');
      buffer.write(sentence);
    }
    flush();
    return chunks.isEmpty ? [clean] : chunks;
  }

  void releaseAll() {
    for (final m in _loaded.values) {
      m.dispose();
    }
    _loaded.clear();
  }
}
