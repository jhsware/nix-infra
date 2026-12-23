// What `action` sends to a node next to `action.sh`: the variables of
// `--env-vars` and the arguments of `--cmd`. Users pass secrets in both, so no
// error here shows a value.
import 'package:nix_infra/escape.dart';

/// A variable for `action.sh`.
typedef ActionVariable = ({String name, String value});

final _variableName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// The variables in [entries], the texts between the commas of `--env-vars`.
///
/// The value is everything after the first `=`, unchanged. An empty entry is
/// ignored. Throws when an entry has no `=` or no valid name (it can be the
/// rest of a value that holds a comma), and when a value holds a control
/// character, such as a line break.
List<ActionVariable> parseActionVariables(Iterable<String> entries) {
  final variables = <ActionVariable>[];
  for (final (index, entry) in entries.indexed) {
    if (entry.trim().isEmpty) continue;
    final equals = entry.indexOf('=');
    // A blank after the comma is not a part of the name.
    final name = equals < 0 ? '' : entry.substring(0, equals).trimLeft();
    if (!_variableName.hasMatch(name)) {
      throw Exception('Entry ${index + 1} of --env-vars is not '
          '<name>=<value>. The name has only letters, digits and "_", and '
          'does not start with a digit. A comma separates the entries, so a '
          'value cannot contain one.');
    }
    final value = checkNoControlChars(
        entry.substring(equals + 1), 'the variable $name',
        secret: true);
    variables.add((name: name, value: value));
  }
  return variables;
}

/// A file for the shell that sets and exports [variables].
String actionEnvFile(Iterable<ActionVariable> variables) => [
      for (final (:name, :value) in variables)
        'export $name='
            '${shellQuote(value, what: 'the variable $name', secret: true)}\n',
    ].join();

/// The words of [text] as a POSIX shell splits them: at blanks and line
/// breaks, with `'...'`, `"..."` and `\` as quotes.
///
/// Nothing is expanded: `$VAR`, `$(...)`, `*`, `;` and `|` are plain text.
/// Throws when a quote is not closed.
List<String> splitShellWords(String text) {
  final words = <String>[];
  // Null between two words. A word can be empty: `''`.
  StringBuffer? word;
  String? quote;
  for (var i = 0; i < text.length; i++) {
    final char = text[i];
    final next = i + 1 < text.length ? text[i + 1] : null;
    if (quote != null && char == quote) {
      quote = null;
    } else if (quote == "'") {
      word!.write(char);
    } else if (char == r'\' &&
        next != null &&
        (quote == null || '\$`"\\\n'.contains(next))) {
      i++;
      // A `\` before a line break joins the two lines.
      if (next != '\n') (word ??= StringBuffer()).write(next);
    } else if (quote == '"') {
      word!.write(char);
    } else if (char == "'" || char == '"') {
      quote = char;
      word ??= StringBuffer();
    } else if (' \t\r\n'.contains(char)) {
      if (word != null) words.add(word.toString());
      word = null;
    } else {
      (word ??= StringBuffer()).write(char);
    }
  }
  if (quote != null) {
    throw Exception('A quote ($quote) in the command is not closed.');
  }
  if (word != null) words.add(word.toString());
  return words;
}

/// The command that makes the folder [folder], which only its owner can
/// open, with an empty `env` and `action.sh`.
String createActionFolderCommand(String folder) => 'umask 077 && '
    '${shellCommand(['mkdir', folder])} && '
    '${shellCommand(['touch', '$folder/env', '$folder/action.sh'])}';

/// The command that runs `action.sh` in [folder] with the variables of the
/// file `env` there and with [arguments].
///
/// The variables are not in the command, where every user of the node can see
/// them, and the file is removed before `action.sh` starts.
String runActionCommand(String folder, Iterable<String> arguments) {
  final env = shellQuote('$folder/env');
  return [
    '. $env && rm -f $env && bash',
    shellQuote('$folder/action.sh'),
    for (final argument in arguments)
      shellQuote(argument, what: 'an argument of the action', secret: true),
  ].join(' ');
}

/// The command that removes [folder].
String removeActionFolderCommand(String folder) =>
    shellCommand(['rm', '-rf', folder]);
