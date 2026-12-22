import 'package:flutter_tts/flutter_tts.dart';

class TtsVoiceOption {
  final String name;
  final String locale;

  const TtsVoiceOption({required this.name, required this.locale});

  String get displayName {
    if (locale.isEmpty) return name;
    return '$locale • $name';
  }
}

/// Обёртка над системным синтезатором речи (flutter_tts).
class TtsService {
  final FlutterTts _tts = FlutterTts();
  bool _initialized = false;
  String _currentVoiceName = '';
  String _currentLocale = '';

  Future<void> init() async {
    if (_initialized) return;
    try {
      await _tts.awaitSpeakCompletion(true);
    } catch (_) {}
    _initialized = true;
  }

  Future<List<TtsVoiceOption>> getVoices() async {
    await init();
    final result = <TtsVoiceOption>[];
    final seen = <String>{};
    try {
      final raw = await _tts.getVoices;
      if (raw is List) {
        for (final item in raw) {
          if (item is Map) {
            final name = (item['name'] ?? '').toString().trim();
            final locale = (item['locale'] ?? '').toString().trim();
            if (name.isEmpty) continue;
            final key = '$locale::$name';
            if (seen.add(key)) {
              result.add(TtsVoiceOption(name: name, locale: locale));
            }
          }
        }
      }
    } catch (_) {}
    result.sort((a, b) {
      final loc = a.locale.toLowerCase().compareTo(b.locale.toLowerCase());
      if (loc != 0) return loc;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return result;
  }

  Future<void> configure({
    required double speedMultiplier,
    String? locale,
    String? voiceName,
    double pitch = 1.0,
  }) async {
    await init();
    // flutter_tts ожидает 0.0..1.0, где ~0.5 — обычная скорость.
    final rate = (0.5 * speedMultiplier).clamp(0.1, 1.0).toDouble();
    try {
      await _tts.setSpeechRate(rate);
      await _tts.setPitch(pitch.clamp(0.5, 2.0).toDouble());
      await _tts.setVolume(1.0);
    } catch (_) {}

    final needLocaleChange =
        locale != null && locale.isNotEmpty && locale != _currentLocale;
    if (needLocaleChange) {
      try {
        await _tts.setLanguage(locale);
        _currentLocale = locale;
        _currentVoiceName = '';
      } catch (_) {}
    }
    final cleanVoice = voiceName?.trim() ?? '';
    if (cleanVoice.isNotEmpty && cleanVoice != _currentVoiceName) {
      try {
        final loc = locale ?? _currentLocale;
        await _tts.setVoice({'name': cleanVoice, 'locale': loc});
        _currentVoiceName = cleanVoice;
        if (loc.isNotEmpty) _currentLocale = loc;
      } catch (_) {
        // Голос мог быть удалён — остаёмся на языке по умолчанию.
      }
    }
  }

  /// Озвучивает текст и ждёт окончания (или прерывания через [stop]).
  /// Возвращает 1 при успешном завершении.
  Future<int> speak(String text) async {
    await init();
    try {
      final res = await _tts.speak(text);
      if (res is int) return res;
      if (res == true) return 1;
      if (res == false) return 0;
      return 1;
    } catch (_) {
      return 0;
    }
  }

  Future<void> stop() async {
    try {
      await _tts.stop();
    } catch (_) {}
  }

  Future<void> dispose() async {
    await stop();
  }
}
