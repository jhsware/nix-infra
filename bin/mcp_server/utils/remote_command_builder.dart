import 'package:nix_infra/escape.dart';

import 'journalctl_command_parser.dart';
import 'remote_command_rules.dart';
import 'strict_command.dart';
import 'systemctl_command_parser.dart';

/// All programs of `remote-command`, sorted by name.
final List<String> remoteCommandPrograms =
    [...remoteCommandRules.keys, 'journalctl', 'systemctl']..sort();

const _onlyPipes = 'Only "|" between allowed programs works. Make a separate '
    'call for each other command';

/// The shell command for [input], the text of a caller of `remote-command`.
/// This, and not [input], is what runs on a node.
///
/// [input] is split at `|` into programs, each of them is held to its rule
/// ([remoteCommandRules], or the parser of systemctl and journalctl), and the
/// command is built from the checked words, each one quoted. Throws a
/// [StrictCommandException] when a part is refused.
///
/// [folders] is a parameter for the tests of the check on the node.
String buildRemoteCommand(
  String input, {
  List<String> folders = readableFolders,
}) {
  if (input.length > maxCommandLength) {
    throw const StrictCommandException(
        'The command is longer than $maxCommandLength characters');
  }
  final parts = _splitAtPipes(input);
  final commands = [for (final part in parts) _splitWords(part)];
  if (commands.length == 1 && commands.single.isEmpty) {
    throw const StrictCommandException('Empty command');
  }
  if (commands.any((words) => words.isEmpty)) {
    throw const StrictCommandException(
        'A "|" needs a program before and after it. $_onlyPipes');
  }

  return [
    for (final (index, words) in commands.indexed)
      _buildProgram(parts[index], words, isFirst: index == 0, folders: folders),
  ].join(' | ');
}

/// Splits [input] at each `|` outside of quotes. A `|` inside quotes stays,
/// and [splitStrict] refuses it.
List<String> _splitAtPipes(String input) {
  final parts = <String>[];
  var start = 0;
  String? quote; // the open quote
  for (var i = 0; i < input.length; i++) {
    final char = input[i];
    if (quote != null) {
      if (char == quote) quote = null;
    } else if (char == "'" || char == '"') {
      quote = char;
    } else if (char == '|') {
      parts.add(input.substring(start, i));
      start = i + 1;
    }
  }
  return parts..add(input.substring(start));
}

List<String> _splitWords(String part) {
  try {
    return splitStrict(part);
  } on StrictCommandException catch (e) {
    throw StrictCommandException('${e.reason}. $_onlyPipes');
  }
}

/// The shell command for one program: the words [words] of the text [part].
String _buildProgram(
  String part,
  List<String> words, {
  required bool isFirst,
  required List<String> folders,
}) {
  final program = words.first;
  try {
    if (program == 'systemctl') {
      final arguments = _textAfter(program, part);
      final validation = SystemctlCommandParser.validate(
          arguments.trim().isEmpty ? 'list-units' : arguments);
      return SystemctlCommandParser.buildCommand(validation.parsedCommand ??
          (throw StrictCommandException('${validation.reason}')));
    }
    if (program == 'journalctl') {
      final validation =
          JournalctlCommandParser.validate(_textAfter(program, part));
      return JournalctlCommandParser.buildCommand(validation.parsedCommand ??
          (throw StrictCommandException('${validation.reason}')));
    }

    final rule = remoteCommandRules[program];
    if (rule != null) {
      return _buildFromRule(program, words.sublist(1), rule,
          isFirst: isFirst, folders: folders);
    }
  } on StrictCommandException catch (e) {
    throw StrictCommandException('$program: ${e.reason}');
  }
  throw StrictCommandException('The program "$program" is not allowed. '
      'Allowed programs: ${remoteCommandPrograms.join(', ')}');
}

/// The text of [part] after the name [program], for a parser that splits the
/// text itself.
String _textAfter(String program, String part) {
  final text = part.trimLeft();
  if (!text.startsWith(program)) {
    throw const StrictCommandException('Write the name without quotes');
  }
  return text.substring(program.length);
}

String _buildFromRule(
  String program,
  List<String> arguments,
  CommandRule rule, {
  required bool isFirst,
  required List<String> folders,
}) {
  final (:options, :operands) = checkOptions(
    [for (final word in arguments) rule.spellings[word] ?? word],
    rule.options,
    refused: rule.refused,
  );
  rule.required.forEach((name, usage) {
    if (!options.any((option) => option.isNamed(name))) {
      throw StrictCommandException('Option "$usage" is missing');
    }
  });
  rule.operands(operands);

  final command = [
    program,
    for (final option in options)
      if (rule.sentAs[option.name] case final name?)
        option.value == null ? name : '$name=${option.value}'
      else
        ...option.words,
  ];
  if (rule.readsFiles) {
    if (operands.isEmpty) {
      if (isFirst) {
        throw const StrictCommandException('Name a file to read');
      }
      // Reads the output of the program before it. tail keeps the last lines
      // in memory, however long they are.
      return _withMemoryLimit(shellCommand(command));
    }
    for (final path in operands) {
      final isReadable = readableFiles.contains(path) ||
          folders.any((folder) => path.startsWith('$folder/'));
      if (!isReadable) {
        throw StrictCommandException('The file "$path" is not allowed. '
            'Allowed: files below ${folders.join(' and ')}, and '
            '${readableFiles.join(', ')}');
      }
    }
    return _readFiles(command, operands, folders);
  }

  final text = shellCommand([...command, ...operands]);
  final devices = rule.devices?.call(operands) ?? const [];
  if (devices.isNotEmpty) {
    return _onlyIf(r'[ -d "/sys/class/net/$f" ]', devices,
        orElse: 'no such network device', text: text);
  }
  if (rule.opensFiles && operands.isNotEmpty) {
    return _onlyIf(r'[ -f "$f" ] || [ -d "$f" ]', operands,
        orElse: 'refused, not a file or folder', text: text);
  }
  if (rule.limitsMemory) return _withMemoryLimit(text);
  if (rule.home case final home?) return 'HOME=${shellQuote(home)} $text';
  return text;
}

/// The shell command that runs [text] when the shell test [test] is true for
/// each of [values], as `$f`. Otherwise it prints [orElse] and the value.
String _onlyIf(String test, List<String> values,
        {required String orElse, required String text}) =>
    '(for f in ${shellCommand(values)}; do $test || { '
    'printf \'$orElse: %s\\n\' "\$f" >&2; exit 1; }; done; $text)';

/// The shell command that runs [text] with at most 512 MiB of memory.
String _withMemoryLimit(String text) => '(ulimit -v 524288 2>/dev/null; $text)';

/// The shell command that runs [command] on the files [paths], after a check
/// on the node that the real path of each is below one of [folders].
///
/// A service that owns a folder in `/var/log` can put a symbolic link there.
/// The shell collects the real paths in `$@`, and [command] gets those. The
/// dot after `realpath` keeps a line break at the end of a file name, which
/// `$( )` would remove: the name without it can be another symbolic link.
String _readFiles(
    List<String> command, List<String> paths, List<String> folders) {
  final files = readableFiles.map(shellQuote).join('|');
  final below = [for (final folder in folders) '${shellQuote(folder)}/*'];
  return '(set --; '
      'for f in ${paths.map(shellQuote).join(' ')}; do '
      'case "\$f" in ($files) set -- "\$@" "\$f"; continue ;; esac; '
      'p=\$(realpath -e -- "\$f" && echo .) || exit 1; '
      'p=\${p%??}; '
      'case "\$p" in (${below.join('|')}) ;; '
      '(*) printf \'refused, outside the allowed folders: %s\\n\' "\$f" >&2; '
      'exit 1 ;; esac; '
      'if [ ! -f "\$p" ]; then '
      'printf \'refused, not a regular file: %s\\n\' "\$f" >&2; exit 1; fi; '
      'set -- "\$@" "\$p"; '
      'done; '
      '${shellCommand(command)} -- "\$@")';
}
