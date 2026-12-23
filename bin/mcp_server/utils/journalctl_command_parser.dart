import 'package:nix_infra/escape.dart';

import 'strict_command.dart';

/// A journalctl command that [JournalctlCommandParser.validate] accepted
class ParsedJournalctlCommand {
  final List<CheckedOption> checkedOptions;
  final List<String> matches;

  // Private: only a checked command can reach buildCommand
  ParsedJournalctlCommand._({
    required this.checkedOptions,
    required this.matches,
  });

  /// The options as words for journalctl
  List<String> get options => [for (final o in checkedOptions) ...o.words];

  @override
  String toString() {
    return 'ParsedJournalctlCommand(options: $options, matches: $matches)';
  }
}

/// Result of journalctl command validation
class JournalctlValidationResult {
  final bool isAllowed;
  final String? reason;
  final ParsedJournalctlCommand? parsedCommand;

  JournalctlValidationResult.allowed(this.parsedCommand)
      : isAllowed = true,
        reason = null;

  JournalctlValidationResult.denied(this.reason)
      : isAllowed = false,
        parsedCommand = null;

  @override
  String toString() {
    if (isAllowed) {
      return 'JournalctlValidationResult(allowed: $parsedCommand)';
    }
    return 'JournalctlValidationResult(denied: $reason)';
  }
}

/// Parser and validator for journalctl commands
/// Only allows read-only, non-destructive options
class JournalctlCommandParser {
  /// The number of lines that is asked for when the caller gives no limit
  static const defaultLines = 1000;

  /// The options that a caller may use: they choose what is shown and how.
  ///
  /// `--no-tail` and `--lines=all` are left out because they undo the limit
  /// of the lines.
  static const List<OptionSpec> allowedOptions = [
    // Unit/service filtering
    OptionSpec.value(['-u', '--unit']),
    OptionSpec.value(['--user-unit']),
    OptionSpec.value(['-t', '--identifier']),

    // Priority/level filtering
    OptionSpec.value(['-p', '--priority']),
    OptionSpec.value(['--facility']),

    // Text filtering
    OptionSpec.value(['-g', '--grep']),
    OptionSpec.optionalValue(
        ['--case-sensitive'], 'true|false|yes|no|on|off|1|0'),

    // Time filtering
    OptionSpec.value(['-S', '--since']),
    OptionSpec.value(['-U', '--until']),
    OptionSpec.optionalValue(
        ['-b', '--boot'], r'all|[0-9a-fA-F]{32}(?:[+-]\d+)?|[+-]?\d+'),

    // Output control
    OptionSpec.value(['-n', '--lines'], pattern: r'\+?\d+'),
    OptionSpec.flag(['-r', '--reverse']),
    OptionSpec.value(['-o', '--output']),
    OptionSpec.value(['--output-fields']),
    OptionSpec.flag(['-e', '--pager-end']),
    OptionSpec.flag(['--no-pager']),
    OptionSpec.flag(['-a', '--all']),
    OptionSpec.flag(['-q', '--quiet']),
    OptionSpec.flag(['--no-hostname']),
    OptionSpec.flag(['--no-full']),
    OptionSpec.flag(['-l', '--full']),
    OptionSpec.flag(['--utc']),
    OptionSpec.flag(['-x', '--catalog']),

    // Journal selection, all on the same machine
    OptionSpec.flag(['-m', '--merge']),
    OptionSpec.flag(['-k', '--dmesg']),
    OptionSpec.flag(['--system']),
    OptionSpec.flag(['--user']),
    OptionSpec.value(['--namespace'], pattern: r'\*|\+?[a-zA-Z0-9._@:\-]+'),

    // Cursor control
    OptionSpec.value(['-c', '--cursor']),
    OptionSpec.value(['--after-cursor']),
    OptionSpec.flag(['--show-cursor']),

    // Information/listing commands
    OptionSpec.flag(['--list-boots']),
    OptionSpec.flag(['--disk-usage']),
    OptionSpec.flag(['--header']),
    OptionSpec.value(['-F', '--field'], pattern: '[A-Z0-9_]+'),
    OptionSpec.flag(['-N', '--fields']),

    // Verification (read-only check)
    OptionSpec.flag(['--verify']),

    // Help
    OptionSpec.flag(['-h', '--help']),
    OptionSpec.flag(['--version']),
  ];

  static const _modifies = 'it modifies journal state';
  static const _endless = 'it does not end';
  static const _otherJournal = 'it reads a journal of the caller\'s choice';

  /// Why some options are not in [allowedOptions].
  static const Map<String, String> refusedOptions = {
    '--flush': _modifies,
    '--relinquish-var': _modifies,
    '--smart-relinquish-var': _modifies,
    '--rotate': _modifies,
    '--vacuum-size': _modifies,
    '--vacuum-time': _modifies,
    '--vacuum-files': _modifies,
    '--sync': _modifies,
    '--setup-keys': _modifies,
    '--force': _modifies,
    '--interval': _modifies,
    '--update-catalog': _modifies,
    '--cursor-file': 'it writes a file',
    '-f': _endless,
    '--follow': _endless,
    '--no-tail': 'it undoes the limit of the lines',
    '-D': _otherJournal,
    '--directory': _otherJournal,
    '-i': _otherJournal,
    '--file': _otherJournal,
    '--root': _otherJournal,
    '--image': _otherJournal,
    '-M': _otherJournal,
    '--machine': _otherJournal,
  };

  /// A field match like `_SYSTEMD_UNIT=nginx.service`.
  static final _matchPattern = RegExp(r'^[A-Z0-9_]+=.*$');

  /// Parses and validates a journalctl command string (options + matches)
  /// Returns a validation result indicating if the command is allowed
  ///
  /// Empty input is allowed: it shows the last [defaultLines] lines.
  static JournalctlValidationResult validate(String input) {
    try {
      final checked = checkOptions(splitStrict(input), allowedOptions,
          refused: refusedOptions);
      for (final match in checked.operands) {
        if (!_matchPattern.hasMatch(match)) {
          return JournalctlValidationResult.denied(
            'The match "$match" is not allowed. '
            'A match has the form FIELD=value, such as _PID=1',
          );
        }
        if (match.contains('..')) {
          return JournalctlValidationResult.denied(
            'Path traversal ("..") is not allowed in match patterns',
          );
        }
      }
      return JournalctlValidationResult.allowed(ParsedJournalctlCommand._(
        checkedOptions: checked.options,
        matches: checked.operands,
      ));
    } on StrictCommandException catch (e) {
      return JournalctlValidationResult.denied(e.reason);
    }
  }

  /// Convenience method to check if a command string is allowed
  static bool isAllowed(String input) {
    return validate(input).isAllowed;
  }

  /// The shell command for [parsed], with every word quoted. This, and not
  /// the text of the caller, is what runs on a node.
  static String buildCommand(ParsedJournalctlCommand parsed) => shellCommand([
        'journalctl',
        '--no-pager',
        if (!parsed.checkedOptions.any((o) => o.isNamed('--lines')))
          '--lines=$defaultLines',
        for (final option in parsed.checkedOptions)
          if (!option.isNamed('--no-pager')) ...option.words,
        ...parsed.matches,
      ]);
}
