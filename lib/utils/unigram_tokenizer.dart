import 'dart:math' as math;

/// Токенизатор SentencePiece Unigram, совместимый с `tokenizer.json`
/// моделей MarianMT (OPUS-MT) в формате HuggingFace `tokenizers`.
///
/// Поддерживает то, что используют модели OPUS-MT:
/// WhitespaceSplit + Metaspace (▁) + Viterbi-сегментация по словарю Unigram,
/// добавление `</s>` в конец и декодирование обратно в текст.
class UnigramTokenizer {
  final Map<String, int> _pieceToId;
  final Map<String, double> _pieceToScore;
  final List<String> _idToPiece;
  final int _maxPieceLength;
  final double _minScore;
  final Set<int> _specialIds;

  final int unkId;
  final int eosId;
  final int padId;

  UnigramTokenizer._({
    required Map<String, int> pieceToId,
    required Map<String, double> pieceToScore,
    required List<String> idToPiece,
    required int maxPieceLength,
    required double minScore,
    required Set<int> specialIds,
    required this.unkId,
    required this.eosId,
    required this.padId,
  })  : _pieceToId = pieceToId,
        _pieceToScore = pieceToScore,
        _idToPiece = idToPiece,
        _maxPieceLength = maxPieceLength,
        _minScore = minScore,
        _specialIds = specialIds;

  int get vocabSize => _idToPiece.length;

  /// Собирает токенизатор из JSON-файла `tokenizer.json`.
  factory UnigramTokenizer.fromTokenizerJson(Map<String, dynamic> json) {
    final model = json['model'];
    if (model is! Map || model['type'] != 'Unigram') {
      throw Exception('Ожидался Unigram-токенизатор (Marian/OPUS-MT)');
    }
    final vocabRaw = model['vocab'];
    if (vocabRaw is! List) {
      throw Exception('В tokenizer.json отсутствует словарь model.vocab');
    }

    final pieceToId = <String, int>{};
    final pieceToScore = <String, double>{};
    final idToPiece = <String>[];
    double minScore = double.infinity;
    int maxLen = 1;

    for (int i = 0; i < vocabRaw.length; i++) {
      final entry = vocabRaw[i];
      if (entry is! List || entry.isEmpty) continue;
      final piece = entry[0].toString();
      final score = entry.length > 1 && entry[1] is num
          ? (entry[1] as num).toDouble()
          : -10.0;
      pieceToId[piece] = i;
      pieceToScore[piece] = score;
      idToPiece.add(piece);
      if (score < minScore) minScore = score;
      if (piece.length > maxLen) maxLen = piece.length;
    }
    if (!minScore.isFinite) minScore = -10.0;

    final specialIds = <int>{};
    int unkId = (model['unk_id'] is num) ? (model['unk_id'] as num).toInt() : 1;
    int eosId = 0;
    int padId = unkId;

    final added = json['added_tokens'];
    if (added is List) {
      for (final item in added) {
        if (item is! Map) continue;
        final content = item['content']?.toString() ?? '';
        final id = item['id'];
        if (id is! num) continue;
        final idInt = id.toInt();
        if (content == '</s>') eosId = idInt;
        if (content == '<pad>') padId = idInt;
        if (content == '<unk>') unkId = idInt;
        specialIds.add(idInt);
      }
    }
    if (padId == unkId && pieceToId.containsKey('<pad>')) {
      padId = pieceToId['<pad>']!;
    }
    if (pieceToId.containsKey('</s>')) eosId = pieceToId['</s>']!;

    return UnigramTokenizer._(
      pieceToId: pieceToId,
      pieceToScore: pieceToScore,
      idToPiece: idToPiece,
      maxPieceLength: maxLen,
      minScore: minScore,
      specialIds: specialIds,
      unkId: unkId,
      eosId: eosId,
      padId: padId,
    );
  }

  /// Кодирует текст в ID токенов с завершающим `</s>`.
  /// Длинные тексты обрезаются до [maxTokens] (включая `</s>`).
  List<int> encode(String text, {int maxTokens = 512}) {
    final ids = <int>[];
    final words = text
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .split(' ')
        .where((w) => w.isNotEmpty);
    final limit = math.max(1, maxTokens - 1);
    for (final word in words) {
      final pieces = _segment('\u2581$word');
      for (final id in pieces) {
        if (ids.length >= limit) break;
        ids.add(id);
      }
      if (ids.length >= limit) break;
    }
    if (ids.isEmpty) {
      // Пустой ввод — один unk, чтобы модель не упала на пустом тензоре.
      ids.add(unkId);
    }
    ids.add(eosId);
    return ids;
  }

  /// Viterbi-сегментация одного слова (уже с префиксом ▁).
  List<int> _segment(String word) {
    final n = word.length;
    if (n == 0) return const [];
    const negInf = -1e300;
    final best = List<double>.filled(n + 1, negInf);
    final prevStart = List<int>.filled(n + 1, -1);
    final prevId = List<int>.filled(n + 1, -1);
    best[0] = 0;

    final unkScore = _minScore - 10.0;
    for (int i = 0; i < n; i++) {
      if (best[i] <= negInf / 2) continue;
      final maxLen = math.min(_maxPieceLength, n - i);
      for (int len = 1; len <= maxLen; len++) {
        final piece = word.substring(i, i + len);
        final score = _pieceToScore[piece];
        if (score == null) continue;
        final candidate = best[i] + score;
        if (candidate > best[i + len]) {
          best[i + len] = candidate;
          prevStart[i + len] = i;
          prevId[i + len] = _pieceToId[piece]!;
        }
      }
      // Неизвестный одиночный символ (как в SentencePiece).
      final unkCandidate = best[i] + unkScore;
      if (unkCandidate > best[i + 1]) {
        best[i + 1] = unkCandidate;
        prevStart[i + 1] = i;
        prevId[i + 1] = unkId;
      }
    }

    final ids = <int>[];
    int pos = n;
    while (pos > 0) {
      final start = prevStart[pos];
      final id = prevId[pos];
      if (start < 0 || id < 0) {
        ids.add(unkId);
        pos -= 1;
        continue;
      }
      ids.add(id);
      pos = start;
    }
    final reversed = ids.reversed.toList();
    // Соседние неизвестные символы схлопываем в один <unk>.
    final result = <int>[];
    for (final id in reversed) {
      if (id == unkId && result.isNotEmpty && result.last == unkId) continue;
      result.add(id);
    }
    return result;
  }

  /// Превращает сгенерированные ID обратно в текст.
  String decode(List<int> ids) {
    final sb = StringBuffer();
    for (final id in ids) {
      if (id == eosId || id == padId) break;
      if (_specialIds.contains(id) || id == unkId) continue;
      if (id < 0 || id >= _idToPiece.length) continue;
      final piece = _idToPiece[id];
      if (piece == '</s>' || piece == '<pad>' || piece == '<unk>') continue;
      sb.write(piece);
    }
    return sb.toString().replaceAll('\u2581', ' ').trim();
  }
}
