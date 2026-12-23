// The strict reading of a command that an MCP caller sends, shared by the
// command parsers of the MCP tools.
//
// A tool never sends the text of the caller. It goes through three steps:
// 1. `splitStrict` splits the text into words, and refuses every character
//    that a shell could act on, also inside quotes.
// 2. `checkOptions` holds the options to the list of the program. Only names
//    on that list pass, so a program is never given an option that the list
//    does not know, or knows with another number of values.
// 3. The parser of the program checks the other words (sub-command, unit
//    names, keys) and builds the command from the checked parts, each word
//    quoted (`shellCommand` of lib/escape.dart).

/// The longest command that [splitStrict] reads, in characters.
const maxCommandLength = 4096;

/// Thrown when a command is refused. [reason] names what is refused, for the
/// caller of the tool.
class StrictCommandException implements Exception {
  const StrictCommandException(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

/// The characters that are refused everywhere, and what each could start.
const _refusedChars = {
  ';': 'command chaining',
  '|': 'command chaining',
  '&': 'command chaining',
  '<': 'redirection',
  '>': 'redirection',
  r'$': 'shell expansion',
  '`': 'shell expansion',
  '(': 'shell expansion',
  ')': 'shell expansion',
};

/// C0 and C1 control characters, and the Unicode line and paragraph
/// separators.
final _controlChar = RegExp(r'[\x00-\x1F\x7F-\x9F\u2028\u2029]');

/// Splits [input] into words at blanks (space and tab), with `'...'` and
/// `"..."` around text that holds blanks. An empty quoted word is a word.
///
/// Throws a [StrictCommandException] when [input] holds one of
/// [_refusedChars] or a control character anywhere, a backslash outside
/// single quotes, or a quote that is not closed.
List<String> splitStrict(String input) {
  if (input.length > maxCommandLength) {
    throw const StrictCommandException(
        'The command is longer than $maxCommandLength characters');
  }
  final chars = input.split('');

  // First, and without looking at quotes: a mistake in reading the quotes
  // below cannot let one of these through.
  for (final char in chars) {
    if (char != '\t' && _controlChar.hasMatch(char)) {
      throw StrictCommandException(
          '${_controlCharName(char)} is not allowed in a command');
    }
    final purpose = _refusedChars[char];
    if (purpose != null) {
      throw StrictCommandException(
          'The character "$char" is not allowed, also not inside quotes: '
          'no $purpose');
    }
  }

  final words = <String>[];
  StringBuffer? word; // null between two words
  String? quote; // the open quote
  for (final char in chars) {
    if (char == r'\' && quote != "'") {
      throw const StrictCommandException(
          r'The character "\" is only allowed inside single quotes');
    }
    if (quote != null) {
      if (char == quote) {
        quote = null;
      } else if (char == '\t') {
        throw const StrictCommandException(
            'A tab is not allowed inside quotes');
      } else {
        word!.write(char);
      }
    } else if (char == ' ' || char == '\t') {
      if (word != null) words.add(word.toString());
      word = null;
    } else {
      word ??= StringBuffer();
      if (char == "'" || char == '"') {
        quote = char;
      } else {
        word.write(char);
      }
    }
  }
  if (quote != null) {
    throw StrictCommandException('The quote $quote is not closed');
  }
  if (word != null) words.add(word.toString());
  return words;
}

String _controlCharName(String char) => switch (char) {
      '\n' => 'A line break',
      '\r' => 'A carriage return',
      _ => 'The control character U+'
          '${char.codeUnitAt(0).toRadixString(16).toUpperCase().padLeft(4, '0')}',
    };

/// Whether an option takes a value.
enum OptionValue {
  none,
  required,

  /// The next word is the value only when it has the form of one.
  optional,
}

/// One option that a program may be given.
///
/// [takes] must be what the program itself does with the option. If the two
/// differ, the program reads a value as an option, or the reverse.
class OptionSpec {
  const OptionSpec.flag(this.names)
      : takes = OptionValue.none,
        pattern = null;

  const OptionSpec.value(this.names, {this.pattern})
      : takes = OptionValue.required;

  const OptionSpec.optionalValue(this.names, String this.pattern)
      : takes = OptionValue.optional;

  /// All names of the option, such as `-n` and `--lines`.
  final List<String> names;

  final OptionValue takes;

  /// The regular expression that a whole value must match; null for any.
  final String? pattern;

  bool accepts(String value) =>
      pattern == null || RegExp('^(?:$pattern)\$').hasMatch(value);

  /// Whether the word [next] after the option is its value. A word that
  /// starts with `-` is one only when a digit follows (`-b -1`), which no
  /// option does.
  bool _takesNext(String next) =>
      (!next.startsWith('-') || RegExp(r'^-[0-9]').hasMatch(next)) &&
      (takes == OptionValue.required || accepts(next));
}

/// An option of a command that [checkOptions] accepted.
class CheckedOption {
  const CheckedOption._(this._spec, this.name, this.value);

  final OptionSpec _spec;

  /// The name that the caller used.
  final String name;

  final String? value;

  /// Whether this is the option that has the name [name].
  bool isNamed(String name) => _spec.names.contains(name);

  /// The option as words for the program.
  List<String> get words {
    final value = this.value;
    if (value == null) return [name];
    if (name.startsWith('--')) return ['$name=$value'];
    // A program takes the value of a short option from the next word only
    // when the option always has one.
    return _spec.takes == OptionValue.optional
        ? ['$name$value']
        : [name, value];
  }
}

/// The words of a command, sorted by [checkOptions].
typedef CheckedWords = ({List<CheckedOption> options, List<String> operands});

/// Sorts [words] into options and operands, and throws a
/// [StrictCommandException] unless every option is in [specs], by its exact
/// name, and has a value when it needs one. No operand starts with `-`.
///
/// `--name=value`, `--name value` and `-n value` are accepted, and combined
/// short options (`-xr`) when none of them takes a value. The word `--` is
/// refused. [refused] gives the reason for options that a caller may expect.
CheckedWords checkOptions(
  List<String> words,
  List<OptionSpec> specs, {
  Map<String, String> refused = const {},
}) {
  OptionSpec specOf(String name) {
    for (final spec in specs) {
      if (spec.names.contains(name)) return spec;
    }
    final reason = refused[name];
    throw StrictCommandException(reason != null
        ? 'Option "$name" is not allowed - $reason'
        : 'Option "$name" is not allowed. Allowed options, by their full '
            'names: ${specs.expand((s) => s.names).join(', ')}');
  }

  final options = <CheckedOption>[];
  final operands = <String>[];
  for (var i = 0; i < words.length; i++) {
    final word = words[i];
    if (!word.startsWith('-')) {
      operands.add(word);
      continue;
    }
    if (word == '-' || word == '--') {
      throw StrictCommandException('The word "$word" is not allowed');
    }

    final isLong = word.startsWith('--');
    if (!isLong && word.length > 2) {
      for (final letter in word.substring(1).split('')) {
        final spec = specOf('-$letter');
        if (spec.takes != OptionValue.none) {
          throw StrictCommandException(
              'Option "-$letter" in "$word" takes a value: write them as two '
              'words, "-$letter <value>"');
        }
        options.add(CheckedOption._(spec, '-$letter', null));
      }
      continue;
    }

    final equals = isLong ? word.indexOf('=') : -1;
    final name = equals < 0 ? word : word.substring(0, equals);
    final spec = specOf(name);
    var value = equals < 0 ? null : word.substring(equals + 1);
    if (spec.takes == OptionValue.none) {
      if (value != null) {
        throw StrictCommandException('Option "$name" takes no value');
      }
    } else if (value == null) {
      if (i + 1 < words.length && spec._takesNext(words[i + 1])) {
        value = words[++i];
      } else if (spec.takes == OptionValue.required) {
        throw StrictCommandException('Option "$name" needs a value. A value '
            'that starts with "-" is written as --name=value');
      }
    }
    if (value != null && !spec.accepts(value)) {
      throw StrictCommandException(
          'The value "$value" of option "$name" is not allowed');
    }
    options.add(CheckedOption._(spec, name, value));
  }
  return (options: options, operands: operands);
}
