class SentenceRange {
  final int start;
  final int end;

  const SentenceRange(this.start, this.end);

  int get length => end - start;
}

bool _isWhitespace(int c) {
  return c == 0x20 ||
      (c >= 0x09 && c <= 0x0D) ||
      c == 0xA0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200A) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202F ||
      c == 0x205F ||
      c == 0x3000;
}

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

final RegExp _hasWordRe = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// Разбивает абзац на предложения и возвращает диапазоны [start, end)
/// в исходной строке (без ведущих/хвостовых пробелов).
/// Учитывает точки в числах (3.14) и сокращения (Mr. Smith не рвётся,
/// если после точки идёт буква без пробела).
List<SentenceRange> splitSentences(String text) {
  final ranges = <SentenceRange>[];
  if (text.trim().isEmpty) return ranges;

  final n = text.length;
  int sentenceStart = 0;

  void push(int end) {
    int s = sentenceStart;
    int e = end;
    while (s < e && _isWhitespace(text.codeUnitAt(s))) {
      s++;
    }
    while (e > s && _isWhitespace(text.codeUnitAt(e - 1))) {
      e--;
    }
    if (e > s) ranges.add(SentenceRange(s, e));
    sentenceStart = end;
  }

  const terminals = {0x2E, 0x21, 0x3F, 0x2026}; // . ! ? …
  const closers = {0x22, 0x27, 0xBB, 0x29, 0x5D, 0x7D};

  int i = 0;
  while (i < n) {
    final c = text.codeUnitAt(i);
    if (c == 0x0A) {
      push(i);
      i++;
      continue;
    }
    if (terminals.contains(c)) {
      int j = i + 1;
      if (c == 0x2E && j < n && _isDigit(text.codeUnitAt(j))) {
        // Десятичная дробь — не конец предложения.
        i = j;
        continue;
      }
      while (j < n &&
          (terminals.contains(text.codeUnitAt(j)) ||
              closers.contains(text.codeUnitAt(j)))) {
        j++;
      }
      if (j >= n || _isWhitespace(text.codeUnitAt(j))) {
        push(j);
        i = j;
        continue;
      }
    }
    i++;
  }
  if (sentenceStart < n) push(n);

  final merged = <SentenceRange>[];
  for (final r in ranges) {
    final piece = text.substring(r.start, r.end);
    final hasWord = _hasWordRe.hasMatch(piece);
    if (!hasWord && merged.isNotEmpty) {
      merged[merged.length - 1] =
          SentenceRange(merged.last.start, r.end);
    } else if (hasWord) {
      merged.add(r);
    }
  }
  return merged;
}
