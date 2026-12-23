import 'package:test/test.dart';

import '../../bin/mcp_server/utils/strict_command.dart';

/// Matches a [StrictCommandException] whose reason contains [text].
Matcher _refusedWith(String text) => throwsA(isA<StrictCommandException>()
    .having((e) => e.reason, 'reason', contains(text)));

void main() {
  group('splitStrict', () {
    test('splits at blanks', () {
      expect(splitStrict('  status \t nginx  '), ['status', 'nginx']);
      expect(splitStrict(''), isEmpty);
      expect(splitStrict('   '), isEmpty);
    });

    test('joins quoted and unquoted text in one word', () {
      expect(splitStrict('--since="1 hour ago"'), ['--since=1 hour ago']);
      expect(splitStrict("a'b c'\"d e\"f"), ['ab cd ef']);
      expect(splitStrict('''"it's" 'say "x"' '''), ["it's", 'say "x"']);
    });

    test('keeps an empty quoted word', () {
      expect(splitStrict('get "" --prefix'), ['get', '', '--prefix']);
      expect(splitStrict("''"), ['']);
    });

    test('takes a backslash inside single quotes as it is', () {
      expect(splitStrict(r"-g 'a\.b'"), ['-g', r'a\.b']);
      expect(splitStrict(r"'a\' b"), [r'a\', 'b']);
    });

    for (final char in [';', '|', '&', '<', '>', r'$', '`', '(', ')']) {
      test('refuses $char, also inside quotes', () {
        final named = _refusedWith('"$char"');
        expect(() => splitStrict('a$char'), named);
        expect(() => splitStrict('a $char b'), named);
        expect(() => splitStrict("'a${char}b'"), named);
        expect(() => splitStrict('"a${char}b"'), named);
      });
    }

    test('refuses ; hidden by a backslash in single quotes', () {
      expect(() => splitStrict(r"'a\' ; id ; '"), _refusedWith('";"'));
    });

    test('refuses control characters and names them', () {
      const names = {
        '\n': 'line break',
        '\r': 'carriage return',
        '\u0000': 'U+0000',
        '\u001b': 'U+001B',
        '\u007f': 'U+007F',
        '\u0085': 'U+0085',
        '\u2028': 'U+2028',
        '\u2029': 'U+2029',
      };
      names.forEach((char, name) {
        expect(() => splitStrict('a${char}b'), _refusedWith(name));
        expect(() => splitStrict("'a${char}b'"), _refusedWith(name));
        expect(() => splitStrict('a$char'), _refusedWith(name));
      });
    });

    test('refuses a tab inside quotes', () {
      expect(() => splitStrict("'a\tb'"), _refusedWith('tab'));
    });

    test('refuses a backslash outside single quotes', () {
      expect(() => splitStrict(r'a\ b'), _refusedWith(r'"\"'));
      expect(() => splitStrict(r'"a\"b"'), _refusedWith(r'"\"'));
      expect(() => splitStrict(r'a\'), _refusedWith(r'"\"'));
    });

    test('refuses a quote that is not closed', () {
      expect(() => splitStrict("status 'a"), _refusedWith("The quote '"));
      expect(() => splitStrict('status "a'), _refusedWith('The quote "'));
      expect(() => splitStrict('"a\'b'), _refusedWith('The quote "'));
    });

    test('refuses more than $maxCommandLength characters', () {
      expect(splitStrict('a' * maxCommandLength), hasLength(1));
      expect(() => splitStrict('a' * (maxCommandLength + 1)),
          _refusedWith('$maxCommandLength'));
    });
  });

  group('checkOptions', () {
    const specs = [
      OptionSpec.flag(['-x', '--extra']),
      OptionSpec.flag(['-r', '--reverse']),
      OptionSpec.value(['-u', '--unit']),
      OptionSpec.value(['-n', '--lines'], pattern: r'\d+'),
      OptionSpec.optionalValue(['-b', '--boot'], r'-?\d+|all'),
    ];

    List<String> optionWords(List<String> words) => [
          for (final option in checkOptions(words, specs).options)
            ...option.words
        ];

    test('sorts options and operands', () {
      final checked = checkOptions(['a', '-x', 'b', '--unit', 'c'], specs);
      expect(checked.operands, ['a', 'b']);
      expect(checked.options.map((o) => o.name), ['-x', '--unit']);
      expect(checked.options.last.value, 'c');
      expect(checked.options.last.isNamed('-u'), isTrue);
      expect(checked.options.last.isNamed('-x'), isFalse);
    });

    test('writes values in the form that the program reads', () {
      expect(optionWords(['--unit=a=b']), ['--unit=a=b']);
      expect(optionWords(['--unit', 'a']), ['--unit=a']);
      expect(optionWords(['-u', 'a']), ['-u', 'a']);
      expect(optionWords(['--unit=-x']), ['--unit=-x']);
      expect(optionWords(['-xr']), ['-x', '-r']);
    });

    test('takes an optional value only when it has the form of one', () {
      expect(optionWords(['-b', '-1']), ['-b-1']);
      expect(optionWords(['--boot', 'all']), ['--boot=all']);
      expect(optionWords(['-b']), ['-b']);
      final checked = checkOptions(['-b', '_PID=1'], specs);
      expect(checked.options.single.value, isNull);
      expect(checked.operands, ['_PID=1']);
      expect(() => optionWords(['--boot=x']), _refusedWith('"x"'));
    });

    test('refuses unknown and abbreviated options', () {
      expect(() => optionWords(['--exec']), _refusedWith('"--exec"'));
      expect(() => optionWords(['--exec=id']), _refusedWith('"--exec"'));
      expect(() => optionWords(['--uni=a']), _refusedWith('"--uni"'));
      expect(() => optionWords(['--extr']), _refusedWith('"--extr"'));
      expect(() => optionWords(['-X']), _refusedWith('"-X"'));
    });

    test('refuses -- and -', () {
      expect(() => optionWords(['a', '--', 'id']), _refusedWith('"--"'));
      expect(() => optionWords(['-']), _refusedWith('"-"'));
    });

    test('refuses a missing value', () {
      expect(() => optionWords(['-u']), _refusedWith('"-u" needs a value'));
      expect(() => optionWords(['--unit', '-x']),
          _refusedWith('"--unit" needs a value'));
    });

    test('refuses a value for an option without one', () {
      expect(() => optionWords(['--extra=1']), _refusedWith('takes no value'));
    });

    test('refuses a value of the wrong form', () {
      expect(() => optionWords(['-n', '1x']), _refusedWith('"1x"'));
      expect(() => optionWords(['--lines=']), _refusedWith('"--lines"'));
    });

    test('refuses combined options with an unknown one or with a value', () {
      expect(() => optionWords(['-xf']), _refusedWith('"-f"'));
      expect(() => optionWords(['-xn']), _refusedWith('"-n" in "-xn"'));
      expect(() => optionWords(['-n50']), _refusedWith('"-n" in "-n50"'));
    });

    test('gives the reason for an option that is refused by name', () {
      expect(
          () => checkOptions(['--follow'], specs,
              refused: {'--follow': 'it does not end'}),
          _refusedWith('"--follow" is not allowed - it does not end'));
    });
  });
}
