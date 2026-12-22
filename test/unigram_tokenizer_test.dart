import 'package:flutter_test/flutter_test.dart';
import 'package:book_translator/utils/unigram_tokenizer.dart';

Map<String, dynamic> _mockTokenizerJson() {
  return {
    'added_tokens': [
      {'id': 0, 'content': '</s>', 'special': true},
      {'id': 1, 'content': '<unk>', 'special': true},
      {'id': 17, 'content': '<pad>', 'special': true},
    ],
    'model': {
      'type': 'Unigram',
      'unk_id': 1,
      'vocab': [
        ['</s>', 0.0],
        ['<unk>', 0.0],
        ['▁hello', -1.0],
        ['▁hel', -3.0],
        ['lo', -2.0],
        ['▁world', -1.2],
        ['▁wor', -2.5],
        ['ld', -2.0],
        ['▁', -5.0],
        ['h', -6.0],
        ['e', -6.0],
        ['l', -6.0],
        ['o', -6.0],
        ['w', -6.0],
        ['r', -6.0],
        ['d', -6.0],
        ['!', -4.0],
        ['<pad>', 0.0],
      ],
    },
  };
}

void main() {
  test('UnigramTokenizer: Viterbi выбирает лучшее разбиение слова', () {
    final tok = UnigramTokenizer.fromTokenizerJson(_mockTokenizerJson());
    // «▁hello» (-1.0) лучше, чем «▁hel» + «lo» (-5.0).
    expect(tok.encode('hello'), [2, 0]);
  });

  test('UnigramTokenizer: несколько слов получают префикс ▁ и </s> в конце',
      () {
    final tok = UnigramTokenizer.fromTokenizerJson(_mockTokenizerJson());
    expect(tok.encode('hello world'), [2, 5, 0]);
  });

  test('UnigramTokenizer: неизвестные символы схлопываются в один <unk>', () {
    final tok = UnigramTokenizer.fromTokenizerJson(_mockTokenizerJson());
    // «▁» + «z» + «z» -> «▁» + один <unk> + </s>
    expect(tok.encode('zz'), [8, 1, 0]);
  });

  test('UnigramTokenizer: декодирование склеивает метапробелы', () {
    final tok = UnigramTokenizer.fromTokenizerJson(_mockTokenizerJson());
    expect(tok.decode([2, 5, 0]), 'hello world');
    // «▁hel» + «lo» + «▁world» = «hello world»
    expect(tok.decode([3, 4, 5, 0]), 'hello world');
  });

  test('UnigramTokenizer: пустой ввод не даёт пустой тензор', () {
    final tok = UnigramTokenizer.fromTokenizerJson(_mockTokenizerJson());
    expect(tok.encode('   '), [1, 0]);
  });

  test('UnigramTokenizer: уважает лимит maxTokens', () {
    final tok = UnigramTokenizer.fromTokenizerJson(_mockTokenizerJson());
    final ids = tok.encode('hello world hello world', maxTokens: 3);
    expect(ids.length, lessThanOrEqualTo(3));
    expect(ids.last, 0);
  });
}
