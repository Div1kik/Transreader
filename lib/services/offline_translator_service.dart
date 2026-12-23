import 'package:google_mlkit_translation/google_mlkit_translation.dart';

class OfflineTranslatorService {
  static final OfflineTranslatorService instance = OfflineTranslatorService._();
  OfflineTranslatorService._();

  final OnDeviceTranslatorModelManager _modelManager =
      OnDeviceTranslatorModelManager();

  static const List<String> supportedLanguageNames = [
    'Russian',
    'English',
    'Ukrainian',
    'German',
    'French',
    'Spanish',
    'Italian',
    'Portuguese',
    'Polish',
    'Czech',
    'Slovak',
    'Dutch',
    'Danish',
    'Swedish',
    'Norwegian',
    'Finnish',
    'Hungarian',
    'Romanian',
    'Greek',
    'Turkish',
    'Arabic',
    'Hindi',
    'Bengali',
    'Indonesian',
    'Thai',
    'Vietnamese',
    'Chinese',
    'Japanese',
    'Korean',
  ];

  TranslateLanguage _mapTargetLang(String targetLanguage) {
    final lower = targetLanguage.toLowerCase();
    if (lower.contains('english') || lower.contains('англ')) {
      return TranslateLanguage.english;
    }
    if (lower.contains('ukrain') || lower.contains('укра')) {
      return TranslateLanguage.ukrainian;
    }
    if (lower.contains('german') ||
        lower.contains('deutsch') ||
        lower.contains('немец')) {
      return TranslateLanguage.german;
    }
    if (lower.contains('french') ||
        lower.contains('franc') ||
        lower.contains('франц')) {
      return TranslateLanguage.french;
    }
    if (lower.contains('spanish') || lower.contains('испан')) {
      return TranslateLanguage.spanish;
    }
    if (lower.contains('italian') || lower.contains('итал')) {
      return TranslateLanguage.italian;
    }
    if (lower.contains('portug') || lower.contains('порт')) {
      return TranslateLanguage.portuguese;
    }
    if (lower.contains('polish') || lower.contains('поль')) {
      return TranslateLanguage.polish;
    }
    if (lower.contains('czech') || lower.contains('чеш')) {
      return TranslateLanguage.czech;
    }
    if (lower.contains('slovak') || lower.contains('словац')) {
      return TranslateLanguage.slovak;
    }
    if (lower.contains('dutch') || lower.contains('нидер')) {
      return TranslateLanguage.dutch;
    }
    if (lower.contains('danish') || lower.contains('дат')) {
      return TranslateLanguage.danish;
    }
    if (lower.contains('swedish') || lower.contains('швед')) {
      return TranslateLanguage.swedish;
    }
    if (lower.contains('norwegian') || lower.contains('норв')) {
      return TranslateLanguage.norwegian;
    }
    if (lower.contains('finnish') || lower.contains('фин')) {
      return TranslateLanguage.finnish;
    }
    if (lower.contains('hungarian') || lower.contains('венг')) {
      return TranslateLanguage.hungarian;
    }
    if (lower.contains('romanian') || lower.contains('румын')) {
      return TranslateLanguage.romanian;
    }
    if (lower.contains('greek') || lower.contains('греч')) {
      return TranslateLanguage.greek;
    }
    if (lower.contains('turkish') || lower.contains('турец')) {
      return TranslateLanguage.turkish;
    }
    if (lower.contains('arabic') || lower.contains('араб')) {
      return TranslateLanguage.arabic;
    }
    if (lower.contains('hindi') || lower.contains('хинди')) {
      return TranslateLanguage.hindi;
    }
    if (lower.contains('bengali') || lower.contains('бенг')) {
      return TranslateLanguage.bengali;
    }
    if (lower.contains('indonesian') || lower.contains('индон')) {
      return TranslateLanguage.indonesian;
    }
    if (lower.contains('thai') ||
        lower.contains('тай') ||
        lower.contains('таиланд')) {
      return TranslateLanguage.thai;
    }
    if (lower.contains('vietnam') || lower.contains('вьет')) {
      return TranslateLanguage.vietnamese;
    }
    if (lower.contains('chinese') || lower.contains('китай')) {
      return TranslateLanguage.chinese;
    }
    if (lower.contains('japanese') || lower.contains('япон')) {
      return TranslateLanguage.japanese;
    }
    if (lower.contains('korean') || lower.contains('корей')) {
      return TranslateLanguage.korean;
    }
    return TranslateLanguage.russian;
  }

  Future<bool> isPairDownloaded({
    TranslateLanguage source = TranslateLanguage.english,
    String targetLanguage = 'Russian',
  }) async {
    final target = _mapTargetLang(targetLanguage);
    final hasSource = await _modelManager.isModelDownloaded(source.bcpCode);
    final hasTarget = await _modelManager.isModelDownloaded(target.bcpCode);
    return hasSource && hasTarget;
  }

  Future<void> downloadLanguagePair({
    TranslateLanguage source = TranslateLanguage.english,
    String targetLanguage = 'Russian',
    void Function(String step)? onProgress,
  }) async {
    final target = _mapTargetLang(targetLanguage);

    if (!await _modelManager.isModelDownloaded(source.bcpCode)) {
      onProgress?.call('Загрузка базового пакета (${source.bcpCode})...');
      final okSource = await _modelManager
          .downloadModel(source.bcpCode, isWifiRequired: false)
          .timeout(
            const Duration(seconds: 90),
            onTimeout: () => throw Exception(
              'Таймаут загрузки (${source.bcpCode}). Проверьте VPN (для Google ML Kit лучше отключить VPN или разрешить «Диспетчер загрузок»).',
            ),
          );
      if (!okSource) {
        throw Exception('Не удалось скачать базовый пакет (${source.bcpCode})');
      }
    }

    if (!await _modelManager.isModelDownloaded(target.bcpCode)) {
      onProgress?.call('Загрузка языкового пакета (${target.bcpCode})...');
      final okTarget = await _modelManager
          .downloadModel(target.bcpCode, isWifiRequired: false)
          .timeout(
            const Duration(seconds: 90),
            onTimeout: () => throw Exception(
              'Таймаут загрузки (${target.bcpCode}). Проверьте VPN (для Google ML Kit лучше отключить VPN или разрешить «Диспетчер загрузок»).',
            ),
          );
      if (!okTarget) {
        throw Exception('Не удалось скачать языковой пакет (${target.bcpCode})');
      }
    }
  }

  /// Определяет исходный язык по письменности текста (для офлайн-движка).
  TranslateLanguage detectSourceLanguage(String text) {
    var jp = 0;
    var kr = 0;
    var cjk = 0;
    var cyr = 0;
    var lat = 0;
    for (final rune in text.runes) {
      if (rune >= 0x3040 && rune <= 0x30FF) {
        jp++;
      } else if (rune >= 0xAC00 && rune <= 0xD7AF) {
        kr++;
      } else if (rune >= 0x4E00 && rune <= 0x9FFF) {
        cjk++;
      } else if (rune >= 0x0400 && rune <= 0x04FF) {
        cyr++;
      } else if ((rune >= 0x41 && rune <= 0x5A) ||
          (rune >= 0x61 && rune <= 0x7A)) {
        lat++;
      }
    }
    if (jp > 0) return TranslateLanguage.japanese;
    if (kr > 0) return TranslateLanguage.korean;
    if (cjk > 0) return TranslateLanguage.chinese;
    if (cyr > 0 && cyr >= lat) return TranslateLanguage.russian;
    return TranslateLanguage.english;
  }

  Future<String> translateText(
    String text, {
    TranslateLanguage? source,
    String targetLanguage = 'Russian',
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '';

    final target = _mapTargetLang(targetLanguage);
    final src = source ?? detectSourceLanguage(trimmed);
    if (src == target) return trimmed;
    await downloadLanguagePair(source: src, targetLanguage: targetLanguage);

    final translator = OnDeviceTranslator(
      sourceLanguage: src,
      targetLanguage: target,
    );
    try {
      return await translator.translateText(trimmed);
    } finally {
      await translator.close();
    }
  }
}
