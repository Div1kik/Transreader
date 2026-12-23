import 'dart:async';
import 'dart:convert';
import 'package:google_mlkit_translation/google_mlkit_translation.dart';
import 'package:http/http.dart' as http;
import 'neural_translator_service.dart';
import 'offline_translator_service.dart';
import 'settings_service.dart';

class ModelRateLimitException implements Exception {
  final String model;
  final int retryAfterSeconds;
  final String rawMessage;

  ModelRateLimitException({
    required this.model,
    required this.retryAfterSeconds,
    required this.rawMessage,
  });

  @override
  String toString() =>
      'Лимит модели $model (пауза ${retryAfterSeconds}с): $rawMessage';
}

class TranslatedParagraphOutput {
  final String translation;
  final Map<String, String> wordAlignMap;

  const TranslatedParagraphOutput({
    required this.translation,
    this.wordAlignMap = const {},
  });
}

class TranslatorService {
  TranslatorSettings settings;
  final Map<String, DateTime> _routeRateLimitedUntil = {};
  final Map<String, DateTime> _routeErrorCooldownUntil = {};

  TranslatorService({required this.settings});

  String _routeKey(ApiProviderProfile provider, String model) =>
      '${provider.id}::$model';

  bool isRouteCoolingDown(ApiProviderProfile provider, String model) {
    final key = _routeKey(provider, model);
    final now = DateTime.now();

    final rateUntil = _routeRateLimitedUntil[key];
    if (rateUntil != null) {
      if (now.isAfter(rateUntil)) {
        _routeRateLimitedUntil.remove(key);
      } else {
        return true;
      }
    }

    final errUntil = _routeErrorCooldownUntil[key];
    if (errUntil != null) {
      if (now.isAfter(errUntil)) {
        _routeErrorCooldownUntil.remove(key);
      } else {
        return true;
      }
    }

    return false;
  }

  int getShortestRateLimitSeconds() {
    if (_routeRateLimitedUntil.isEmpty) return 0;
    final now = DateTime.now();
    int minSec = 999999;
    for (final until in _routeRateLimitedUntil.values) {
      final diff = until.difference(now).inSeconds;
      if (diff > 0 && diff < minSec) {
        minSec = diff;
      }
    }
    return minSec == 999999 ? 0 : minSec;
  }

  bool _isCyrillic(String text) {
    return RegExp(r'[а-яА-ЯёЁ]').hasMatch(text);
  }

  Map<String, String> _buildProviderHeaders(ApiProviderProfile provider) {
    final isOpenRouter = provider.endpointUrl.contains('openrouter.ai');
    return <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      'Authorization': 'Bearer ${provider.apiKey}',
      if (isOpenRouter) ...{
        'HTTP-Referer': 'https://github.com/Div1kik/Transreader',
        'X-Title': 'TransReader',
      },
    };
  }

  Future<String> translateSelection({
    required String selectedText,
    required String targetLanguage,
  }) async {
    final clean = selectedText.trim();
    if (clean.isEmpty) return '';

    final sourceLang =
        OfflineTranslatorService.instance.detectSourceLanguage(clean);
    final effectiveTarget = sourceLang == TranslateLanguage.russian
        ? 'English'
        : targetLanguage;

    if (settings.engineMode == TranslationEngineMode.offlineNeural) {
      try {
        final translated = await _translateWithNeural(
          [clean],
          effectiveTarget,
          null,
        );
        return translated.isNotEmpty ? translated.first.translation : '';
      } catch (_) {
        return OfflineTranslatorService.instance.translateText(
          clean,
          source: sourceLang,
          targetLanguage: effectiveTarget,
        );
      }
    }

    if (settings.engineMode == TranslationEngineMode.offlineLocal ||
        !settings.hasAnyOnlineKey) {
      return OfflineTranslatorService.instance.translateText(
        clean,
        source: sourceLang,
        targetLanguage: effectiveTarget,
      );
    }

    try {
      final translated = await translateBatchWithAlignments(
        paragraphs: [clean],
        previousContext: const [],
        targetLanguage: effectiveTarget,
      );
      return translated.isNotEmpty ? translated.first.translation : '';
    } catch (_) {
      return OfflineTranslatorService.instance.translateText(
        clean,
        source: sourceLang,
        targetLanguage: effectiveTarget,
      );
    }
  }

  Future<String> findCounterpartWordInContext({
    required String tappedWord,
    required String sourceParagraph,
    required String targetParagraph,
    required double relativePosition,
  }) async {
    final cleanWord = tappedWord.trim();
    if (cleanWord.isEmpty) return '';

    final isRussianTap = _isCyrillic(cleanWord);
    final targetLang = isRussianTap ? 'English' : settings.targetLanguage;

    final mlKitReady = await OfflineTranslatorService.instance.isPairDownloaded(
      targetLanguage: settings.targetLanguage,
    );

    if (mlKitReady) {
      try {
        final translated = await OfflineTranslatorService.instance
            .translateText(
              cleanWord,
              source: isRussianTap
                  ? TranslateLanguage.russian
                  : TranslateLanguage.english,
              targetLanguage: targetLang,
            )
            .timeout(const Duration(milliseconds: 350));
        if (translated.trim().isNotEmpty) {
          return translated.trim();
        }
      } catch (_) {}
    }

    return '';
  }

  Future<List<TranslatedParagraphOutput>> _translateWithOfflineMlKit(
    List<String> paragraphs,
    String targetLanguage,
    void Function(String activeModel)? onModelSelected,
  ) async {
    onModelSelected?.call('Offline ML Kit');
    final results = <TranslatedParagraphOutput>[];
    for (final p in paragraphs) {
      final tr = await OfflineTranslatorService.instance.translateText(
        p,
        targetLanguage: targetLanguage,
      );
      results.add(TranslatedParagraphOutput(translation: tr));
    }
    return results;
  }

  /// Офлайн-нейроперевод (OPUS-MT через ONNX Runtime).
  /// Поддерживаемые пары (EN↔RU) идут через нейромодель, если она скачана;
  /// остальные языки и пары автоматически переводятся через ML Kit.
  Future<List<TranslatedParagraphOutput>> _translateWithNeural(
    List<String> paragraphs,
    String targetLanguage,
    void Function(String activeModel)? onModelSelected,
  ) async {
    final results = <TranslatedParagraphOutput>[];
    bool announced = false;
    for (final p in paragraphs) {
      final model = NeuralTranslatorService.instance.modelForText(
        text: p,
        targetLanguage: targetLanguage,
      );
      if (model == null) {
        final tr = await OfflineTranslatorService.instance.translateText(
          p,
          targetLanguage: targetLanguage,
        );
        results.add(TranslatedParagraphOutput(translation: tr));
        continue;
      }
      final installed =
          await NeuralTranslatorService.instance.isInstalled(model.id);
      if (!installed) {
        if (settings.fallbackToOfflineOnError) {
          final tr = await OfflineTranslatorService.instance.translateText(
            p,
            targetLanguage: targetLanguage,
          );
          results.add(TranslatedParagraphOutput(translation: tr));
          continue;
        }
        throw Exception(
          'Офлайн-нейромодель «${model.title}» не скачана. '
          'Откройте Настройки → Офлайн-нейроперевод и скачайте модель '
          '(или включите страховку офлайн-переводом при сбое в настройках).',
        );
      }
      if (!announced) {
        announced = true;
        onModelSelected?.call('Офлайн OPUS-MT (${model.id})');
      }
      final tr = await NeuralTranslatorService.instance.translate(
        modelId: model.id,
        text: p,
      );
      results.add(TranslatedParagraphOutput(translation: tr));
    }
    return results;
  }

  Future<List<TranslatedParagraphOutput>> translateBatchWithAlignments({
    required List<String> paragraphs,
    required List<String> previousContext,
    required String targetLanguage,
    void Function(String activeModel)? onModelSelected,
  }) async {
    if (paragraphs.isEmpty) return [];

    if (settings.engineMode == TranslationEngineMode.offlineNeural) {
      return _translateWithNeural(paragraphs, targetLanguage, onModelSelected);
    }

    if (settings.engineMode == TranslationEngineMode.offlineLocal) {
      return _translateWithOfflineMlKit(
        paragraphs,
        targetLanguage,
        onModelSelected,
      );
    }

    final providers = settings.effectiveProviders;
    if (providers.isEmpty) {
      if (settings.fallbackToOfflineOnError) {
        return _translateWithOfflineMlKit(
          paragraphs,
          targetLanguage,
          onModelSelected,
        );
      }
      throw Exception(
        'Не подключён ни один ИИ-провайдер: добавьте ключ в настройках или переключитесь на Офлайн-словарь',
      );
    }

    final routes = <({ApiProviderProfile provider, String model})>[];
    for (final p in providers) {
      for (final m in p.models) {
        routes.add((provider: p, model: m));
      }
    }

    final availableRoutes = routes
        .where((r) => !isRouteCoolingDown(r.provider, r.model))
        .toList();

    if (availableRoutes.isEmpty) {
      if (settings.fallbackToOfflineOnError) {
        return _translateWithOfflineMlKit(
          paragraphs,
          targetLanguage,
          onModelSelected,
        );
      }
      final waitSec = getShortestRateLimitSeconds();
      if (waitSec > 0) {
        throw ModelRateLimitException(
          model: '${routes.first.provider.name}: ${routes.first.model}',
          retryAfterSeconds: waitSec.clamp(3, 90),
          rawMessage: 'Все подключённые модели временно в лимите',
        );
      }
      throw Exception(
        'Все провайдеры отклонили запрос (проверьте модели и ключи в настройках)',
      );
    }

    final errorSummary = <String>[];

    for (final route in availableRoutes) {
      final badge = '${route.provider.name} • ${route.model}';
      onModelSelected?.call(badge);

      try {
        return await _callRouteWithRetry(
          provider: route.provider,
          model: route.model,
          paragraphs: paragraphs,
          previousContext: previousContext,
          targetLanguage: targetLanguage,
        );
      } on ModelRateLimitException catch (rateErr) {
        _routeRateLimitedUntil[_routeKey(route.provider, route.model)] =
            DateTime.now().add(Duration(seconds: rateErr.retryAfterSeconds));
        errorSummary.add('${route.provider.name}: 429 лимит');
        continue;
      } catch (e) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        _routeErrorCooldownUntil[_routeKey(route.provider, route.model)] =
            DateTime.now().add(const Duration(seconds: 20));
        if (errorSummary.length < 3) {
          errorSummary.add(msg);
        }
        continue;
      }
    }

    if (settings.fallbackToOfflineOnError) {
      try {
        return await _translateWithOfflineMlKit(
          paragraphs,
          targetLanguage,
          onModelSelected,
        );
      } catch (_) {}
    }

    final waitSec = getShortestRateLimitSeconds();
    if (waitSec > 0) {
      throw ModelRateLimitException(
        model: availableRoutes.first.model,
        retryAfterSeconds: waitSec.clamp(3, 90),
        rawMessage: errorSummary.join(' | '),
      );
    }

    throw Exception(
      errorSummary.isNotEmpty
          ? errorSummary.join(' | ')
          : 'Ни одна из подключённых моделей не ответила',
    );
  }

  Future<List<TranslatedParagraphOutput>> _callRouteWithRetry({
    required ApiProviderProfile provider,
    required String model,
    required List<String> paragraphs,
    required List<String> previousContext,
    required String targetLanguage,
  }) async {
    const maxAttempts = 2;
    Exception? attemptError;

    for (int attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        return await _sendRequest(
          provider: provider,
          model: model,
          paragraphs: paragraphs,
          previousContext: previousContext,
          targetLanguage: targetLanguage,
        );
      } on ModelRateLimitException {
        rethrow;
      } catch (e) {
        final text = e.toString();
        if (text.contains('(400)') ||
            text.contains('(401)') ||
            text.contains('(403)') ||
            text.contains('(404)')) {
          rethrow;
        }
        attemptError = e is Exception ? e : Exception(text);
        if (attempt < maxAttempts) {
          await Future.delayed(Duration(milliseconds: 700 * attempt));
        }
      }
    }
    throw attemptError ??
        Exception('Ошибка запроса к ${provider.name} ($model)');
  }

  String _cleanTokenKey(String raw) {
    return raw
        .toLowerCase()
        .replaceAll('ё', 'е')
        .replaceAll(RegExp(r"[^\p{L}\p{N}'’-]", unicode: true), '')
        .trim();
  }

  static String _promptLanguageName(String raw) {
    final t = raw.trim().toLowerCase();
    const map = <String, String>{
      'russian': 'русский',
      'english': 'английский',
      'ukrainian': 'украинский',
      'german': 'немецкий',
      'french': 'французский',
      'spanish': 'испанский',
      'italian': 'итальянский',
      'polish': 'польский',
      'kazakh': 'казахский',
      'turkish': 'турецкий',
      'japanese': 'японский',
      'chinese': 'китайский',
      'korean': 'корейский',
    };
    for (final entry in map.entries) {
      if (t.startsWith(entry.key)) return entry.value;
    }
    return raw.trim();
  }

  Future<List<TranslatedParagraphOutput>> _sendRequest({
    required ApiProviderProfile provider,
    required String model,
    required List<String> paragraphs,
    required List<String> previousContext,
    required String targetLanguage,
  }) async {
    final uri = Uri.parse(provider.endpointUrl);

    final contextBlock = previousContext.isEmpty
        ? 'Начало документа / главы.'
        : previousContext.join('\n');

    final numberedInput = <String, String>{};
    for (int i = 0; i < paragraphs.length; i++) {
      numberedInput['$i'] = paragraphs[i];
    }

    final isTechnical = settings.styleMode == TranslationStyleMode.technical;
    final depth = settings.translationDepth;
    final langName = _promptLanguageName(targetLanguage);

    final systemPrompt = isTechnical
        ? '''
Ты профессиональный технический переводчик документации, стандартов, спецификаций и деловых отчётов. Переводишь на $langName язык.
Твоя задача — выполнить точный, терминологически выверенный и единообразный технический перевод И построить для каждого абзаца карту соответствий значащих слов ("align").

Строгие правила:
1. Соблюдай отраслевую терминологию, стандарты и точные формулировки без художественных вольностей. Один и тот же термин переводи одинаково во всех абзацах и опирайся на предыдущий контекст.
2. Числа, единицы измерения, коды стандартов, артикулы, формулы, идентификаторы кода, URL и аббревиатуры (ASTM, ISO, GOST, MPa, kN, mm и др.) сохраняй без искажений.
3. Не добавляй пояснений, не пересказывай и не выбрасывай смысл; сохраняй структуру абзацев и переносы строк.
4. Переводи каждый абзац из входного JSON-объекта ("0", "1", ...), не пропуская пункты и не объединяя абзацы.
5. Для каждого абзаца сформируй объект "align": словарь вида {"слово_из_перевода": "word_from_source"}, связывающий все значащие термины и слова ровно в той словоформе, как они написаны в тексте (без артиклей the, a, an и предлогов).
6. Ответь СТРОГО валидным JSON-объектом без markdown-обёрток:
{"items": [{"translation": "перевод абзаца 0", "align": {"испытание": "test", "нагрузка": "load"}}, ...]}
'''
        : '''
Ты опытный литературный переводчик и редактор художественной прозы, комиксов и манги. Переводишь на $langName язык.
Твоя задача — сделать живой, естественный, литературный перевод, сохраняющий голос автора и персонажей, И построить для каждого абзаца карту соответствий значащих слов ("align"), чтобы читатель мог нажать на любое слово в переводе или оригинале и увидеть его точный эквивалент.

Строгие правила качества:
1. Смысл, интонация и художественность важнее буквальности. Не оставляй подстрочник и кальку: перестраивай фразы так, чтобы они звучали как текст, изначально написанный на этом языке. Сохраняй атмосферу, ритм, юмор, сарказм, напряжение и недосказанность; используй живые идиомы и естественные обороты вместо пословного перевода.
2. Держи единый голос персонажей и регистр речи (грубый, вежливый, формальный, детский, ироничный) во всём тексте и опирайся на предыдущий контекст. Для реплик в комиксах и манге переводи коротко, ёмко и живо, как настоящая речь.
3. Имена собственные, топонимы, титулы, названия кланов и термины переводи/транслитерируй в едином стиле и склоняй по правилам языка (например: Uthas -> Утас, Veradis -> Верадис, Forn Forest -> лес Форн). Не переводи имена нарицательными словами и не меняй их написание от абзаца к абзацу.
4. Не добавляй от себя сюжетных деталей, не пересказывай и не сокращай смысл; не оставляй в переводе английских слов, кроме имён и реалий без перевода; не смягчай и не цензурируй авторские выражения.
5. Сохраняй разбиение на абзацы, переносы строк и авторскую пунктуацию (многоточия, тире, !?, курсив): прямую речь оформляй в кавычках «...» или через тире по правилам языка; числа, единицы, URL и код не искажай.
6. Следи за согласованием родов, падежей, чисел и местоимений, опираясь на контекст предыдущих абзацев и соседние абзацы пакета.
7. Для каждого абзаца сформируй объект "align": словарь вида {"слово_из_перевода": "word_from_source"}, связывающий все значащие слова (существительные, глаголы, прилагательные, наречия, имена) ровно в той словоформе, как они написаны в тексте! Не включай в "align" артикли (the, a, an) и предлоги.
8. Ответь СТРОГО валидным JSON-объектом без markdown-обёрток и без пояснений до/после JSON:
{"items": [{"translation": "перевод абзаца 0", "align": {"котел": "cauldron", "массивную": "hulking"}}, ...]}
''';

    final userPrompt = '''
ПРЕДЫДУЩИЙ КОНТЕКСТ (оригинал для понимания терминов, родов и имён — не включать в ответ):
$contextBlock

АБЗАЦЫ ДЛЯ ПЕРЕВОДА И ВЫРАВНИВАНИЯ СЛОВ (ровно ${paragraphs.length} шт.):
${jsonEncode(numberedInput)}
''';

    final temperature = isTechnical
        ? 0.1
        : depth == TranslationDepth.fast
            ? 0.2
            : depth == TranslationDepth.deep
                ? 0.3
                : 0.32;

    final content = await _postChat(
      uri: uri,
      provider: provider,
      model: model,
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      temperature: temperature,
    );

    var result = _parseItemsResponse(
      content: content,
      model: model,
      paragraphs: paragraphs,
      targetLanguage: targetLanguage,
    );

    // Глубокая художественная глубина: второй проход — литературная
    // редактура чернового перевода с учётом контекста.
    if (depth == TranslationDepth.deep && !isTechnical) {
      try {
        final draftJson = <String, Map<String, String>>{
          for (int i = 0; i < paragraphs.length; i++)
            '$i': {
              'source': paragraphs[i],
              'draft': result[i].translation,
            },
        };
        final polishSystem = '''
Ты — старший литературный редактор и переводчик художественной прозы. Переводишь на $langName язык.
Ниже дан черновой перевод абзацев вместе с оригиналом. Отредактируй черновик так, чтобы получился по-настоящему художественный, естественный и точный текст.

Правила редактуры:
1. Убери кальку, канцеляризмы и «машинные» обороты; сделай речь живой и ритмичной, сохранив смысл, атмосферу, юмор и напряжение оригинала.
2. Сверь каждую фразу с оригиналом: ничего не выдумывай, не сокращай и не теряй детали; поправь неточности и неудачные слова.
3. Проверь единообразие имён собственных, терминов, голосов персонажей и регистра речи по предыдущему контексту; склонения и согласования — по правилам языка.
4. Сохрани разбиение на абзацы, переносы и авторскую пунктуацию; реплики комиксов — коротко и живо.
5. Для каждого абзаца верни финальный перевод и обновлённую карту "align" вида {"слово_из_перевода": "word_from_source"} по тем же правилам (без артиклей и предлогов).
6. Ответь СТРОГО валидным JSON-объектом без markdown-обёрток:
{"items": [{"translation": "финальный перевод абзаца 0", "align": {"котел": "cauldron"}}, ...]}
''';
        final polishUser = '''
ПРЕДЫДУЩИЙ КОНТЕКСТ (оригинал):
$contextBlock

ОРИГИНАЛ И ЧЕРНОВИК ПЕРЕВОДА (ровно ${paragraphs.length} шт.):
${jsonEncode(draftJson)}
''';
        final polishedContent = await _postChat(
          uri: uri,
          provider: provider,
          model: model,
          systemPrompt: polishSystem,
          userPrompt: polishUser,
          temperature: 0.45,
        );
        result = _parseItemsResponse(
          content: polishedContent,
          model: model,
          paragraphs: paragraphs,
          targetLanguage: targetLanguage,
        );
      } catch (_) {
        // Редактура не удалась (лимит, сеть, кривой JSON) — оставляем
        // черновой перевод, чтобы не терять результат.
      }
    }

    return result;
  }

  Future<String> _postChat({
    required Uri uri,
    required ApiProviderProfile provider,
    required String model,
    required String systemPrompt,
    required String userPrompt,
    required double temperature,
  }) async {
    final body = jsonEncode({
      'model': model,
      'temperature': temperature,
      'messages': [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userPrompt},
      ],
    });

    final response = await http
        .post(
          uri,
          headers: _buildProviderHeaders(provider),
          body: body,
        )
        .timeout(const Duration(seconds: 65));

    if (response.statusCode == 429) {
      final retryHeader = response.headers['retry-after'];
      int waitSec = int.tryParse(retryHeader ?? '') ?? 15;
      if (waitSec < 3) waitSec = 10;
      if (waitSec > 90) waitSec = 60;
      throw ModelRateLimitException(
        model: model,
        retryAfterSeconds: waitSec,
        rawMessage: 'HTTP 429 Too Many Requests',
      );
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final bodyLower = response.body.toLowerCase();
      if (bodyLower.contains('rate_limit') ||
          bodyLower.contains('rate limit') ||
          bodyLower.contains('quota')) {
        throw ModelRateLimitException(
          model: model,
          retryAfterSeconds: 20,
          rawMessage: 'API ${response.statusCode}',
        );
      }
      final shortBody = response.body.length > 140
          ? '${response.body.substring(0, 140)}...'
          : response.body;
      throw Exception(
        '${provider.name} (${response.statusCode}): $shortBody',
      );
    }

    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final content =
        decoded['choices']?[0]?['message']?['content']?.toString() ?? '';
    if (content.isEmpty) {
      throw Exception('Пустой ответ от модели $model');
    }
    return content;
  }

  List<TranslatedParagraphOutput> _parseItemsResponse({
    required String content,
    required String model,
    required List<String> paragraphs,
    required String targetLanguage,
  }) {
    final cleanJson = _extractJsonObject(content);
    final parsedContent = jsonDecode(cleanJson);

    final itemsRaw = parsedContent['items'];
    final translationsFallback = parsedContent['translations'];

    if (itemsRaw is List && itemsRaw.length == paragraphs.length) {
      final result = <TranslatedParagraphOutput>[];
      for (int i = 0; i < itemsRaw.length; i++) {
        final item = itemsRaw[i];
        if (item is! Map) {
          throw Exception('Некорректный элемент #$i в ответе модели $model');
        }
        final tr = (item['translation'] ?? '').toString().trim();
        final src = paragraphs[i].trim();
        if (tr.isEmpty) {
          throw Exception('Модель $model вернула пустой перевод абзаца #$i');
        }
        if (targetLanguage.toLowerCase().contains('russian') &&
            src.length > 25 &&
            !_isCyrillic(tr)) {
          throw Exception('Модель $model не перевела абзац #$i на русский язык');
        }

        final biMap = <String, String>{};
        final rawAlign = item['align'];
        if (rawAlign is Map) {
          rawAlign.forEach((k, v) {
            final cleanK = _cleanTokenKey(k.toString());
            final cleanV = _cleanTokenKey(v.toString());
            if (cleanK.isNotEmpty && cleanV.isNotEmpty) {
              biMap[cleanK] = cleanV;
              biMap[cleanV] = cleanK;
            }
          });
        }

        result.add(
          TranslatedParagraphOutput(
            translation: tr,
            wordAlignMap: biMap,
          ),
        );
      }
      return result;
    }

    if (translationsFallback is List &&
        translationsFallback.length == paragraphs.length) {
      final result = <TranslatedParagraphOutput>[];
      for (int i = 0; i < translationsFallback.length; i++) {
        final tr = translationsFallback[i].toString().trim();
        final src = paragraphs[i].trim();
        if (tr.isEmpty) {
          throw Exception('Модель $model вернула пустой перевод абзаца #$i');
        }
        if (targetLanguage.toLowerCase().contains('russian') &&
            src.length > 25 &&
            !_isCyrillic(tr)) {
          throw Exception('Модель $model не перевела абзац #$i на русский язык');
        }
        result.add(TranslatedParagraphOutput(translation: tr));
      }
      return result;
    }

    throw Exception(
      'Модель $model вернула неверное число абзацев вместо ${paragraphs.length}',
    );
  }

  String _extractJsonObject(String raw) {
    final start = raw.indexOf('{');
    final end = raw.lastIndexOf('}');
    if (start != -1 && end != -1 && end > start) {
      return raw.substring(start, end + 1);
    }
    return raw;
  }
}
