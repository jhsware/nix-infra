import 'package:nix_infra/escape.dart';

import 'strict_command.dart';

/// A cscli command that [CscliCommandParser.validate] accepted
class ParsedCscliCommand {
  final String command;
  final String? subcommand;
  final List<CheckedOption> checkedOptions;

  /// The words after the command that are not options, such as an alert id
  final List<String> arguments;

  // Private: only a checked command can reach buildCommand
  ParsedCscliCommand._({
    required this.command,
    required this.subcommand,
    required this.checkedOptions,
    required this.arguments,
  });

  /// The options as words for cscli
  List<String> get options => [for (final o in checkedOptions) ...o.words];

  @override
  String toString() {
    return 'ParsedCscliCommand(command: $command, subcommand: $subcommand, '
        'options: $options, arguments: $arguments)';
  }
}

/// Result of cscli command validation
class CscliValidationResult {
  final bool isAllowed;
  final String? reason;
  final ParsedCscliCommand? parsedCommand;

  CscliValidationResult.allowed(this.parsedCommand)
      : isAllowed = true,
        reason = null;

  CscliValidationResult.denied(this.reason)
      : isAllowed = false,
        parsedCommand = null;

  @override
  String toString() {
    if (isAllowed) {
      return 'CscliValidationResult(allowed: $parsedCommand)';
    }
    return 'CscliValidationResult(denied: $reason)';
  }
}

/// Parser and validator for cscli (CrowdSec) commands
/// Only allows read-only, non-destructive commands using a whitelist approach
class CscliCommandParser {
  /// Allowed command + subcommand pairs (whitelist)
  /// Commands with empty sets have no subcommands
  static const Map<String, Set<String>> allowedCommands = {
    // Decision/alert queries
    'decisions': {'list'},
    'alerts': {'list', 'inspect'},

    'metrics': {'list', 'show'},

    // Hub queries
    'hub': {'list'},

    // Infrastructure queries
    'bouncers': {'list'},
    'machines': {'list'},

    // API status checks
    'lapi': {'status'},
    'capi': {'status'},

    // Explain (standalone)
    'explain': {},

    // Installed component queries
    'parsers': {'list'},
    'scenarios': {'list'},
    'postoverflows': {'list'},
    'collections': {'list'},

    // Config (read-only)
    'config': {'show'},
  };

  /// Commands of [allowedCommands] that also run without a subcommand
  static const Set<String> standaloneCommands = {'metrics', 'explain'};

  /// Explicitly denied destructive commands for clear error messages
  static const Map<String, Set<String>> deniedCommands = {
    'decisions': {'delete', 'add'},
    'alerts': {'delete'},
    'machines': {'remove', 'add'},
    'bouncers': {'delete', 'add'},
    'hub': {'remove', 'upgrade', 'install', 'update'},
    'config': {'restore', 'backup'},
    'console': {'enroll', 'disable', 'enable', 'status'},
    'simulation': {'enable', 'disable'},
  };

  /// Entirely denied commands (all subcommands blocked)
  static const Set<String> deniedCommandsAll = {
    'papi',
  };

  // The options below are those of cscli 1.8. The same letter means other
  // things in other commands (`-d` is --details or --dsn), so each command
  // has its own list.

  static const _help = OptionSpec.flag(['-h', '--help']);
  static const _color = OptionSpec.value(['--color'], pattern: 'yes|no|auto');
  static const _common = [
    OptionSpec.value(['-o', '--output'], pattern: 'human|json|raw'),
    _color,
    _help,
  ];

  static const _filters = [
    OptionSpec.flag(['-a', '--all']),
    OptionSpec.value(['--since']),
    OptionSpec.value(['--until']),
    OptionSpec.value(['--scope']),
    OptionSpec.value(['-v', '--value']),
    OptionSpec.value(['-s', '--scenario']),
    OptionSpec.value(['-i', '--ip']),
    OptionSpec.value(['-r', '--range']),
    OptionSpec.value(['--origin']),
    OptionSpec.value(['-l', '--limit'], pattern: r'\d+'),
    OptionSpec.flag(['-m', '--machine']),
    OptionSpec.flag(['--contained']),
  ];

  static const _items = [
    ..._common,
    OptionSpec.flag(['-a', '--all']),
  ];

  /// The options that a caller may use with each command. A command that is
  /// not here takes [_common].
  static const Map<String, List<OptionSpec>> allowedOptions = {
    'decisions list': [
      ..._common,
      ..._filters,
      OptionSpec.value(['-t', '--type']),
      OptionSpec.flag(['--no-simu']),
    ],
    'alerts list': [
      ..._common,
      ..._filters,
      OptionSpec.value(['--type']),
      OptionSpec.value(['--kind']),
    ],
    'alerts inspect': [
      ..._common,
      OptionSpec.flag(['-d', '--details']),
    ],
    'metrics': _metrics,
    'metrics show': _metrics,
    'hub list': _items,
    'parsers list': _items,
    'scenarios list': _items,
    'postoverflows list': _items,
    'collections list': _items,
    'explain': [
      ..._common,
      OptionSpec.value(['-l', '--log']),
      OptionSpec.value(['-t', '--type']),
      OptionSpec.value(['--labels']),
      OptionSpec.flag(['-v', '--verbose']),
      OptionSpec.flag(['--failures']),
      OptionSpec.flag(['--only-successful-parsers']),
    ],
    // No --output: json and raw print the whole configuration, with the
    // password of the database.
    'config show': [_color, _help],
  };

  static const _metrics = [
    ..._common,
    OptionSpec.flag(['--no-unit']),
  ];

  static const _callersFile = 'it reads a file of the caller\'s choice';

  /// Why some options are not in [allowedOptions].
  static const Map<String, String> refusedOptions = {
    '-c': _callersFile,
    '--config': _callersFile,
    '-f': _callersFile,
    '--file': _callersFile,
    '--dsn': _callersFile,
    '--url': 'it reaches an address of the caller\'s choice',
    '--crowdsec': 'it names a program to run',
    '--key': 'it can show secrets of the configuration',
  };

  /// Parses and validates a cscli command string
  /// Returns a validation result indicating if the command is allowed
  ///
  /// The command and its subcommand are the first words: the options that
  /// are allowed depend on them.
  static CscliValidationResult validate(String input) {
    try {
      final words = splitStrict(input);
      if (words.isEmpty) {
        return CscliValidationResult.denied('Empty command');
      }
      return _validateWords(words);
    } on StrictCommandException catch (e) {
      return CscliValidationResult.denied(e.reason);
    }
  }

  static CscliValidationResult _validateWords(List<String> words) {
    if (words.first.startsWith('-')) {
      return CscliValidationResult.denied(
        'No command specified: the command comes before the options. '
        'Available commands: ${allowedCommands.keys.join(", ")}',
      );
    }

    final command = words.first.toLowerCase();
    final second = words.length > 1 && !words[1].startsWith('-')
        ? words[1].toLowerCase()
        : null;

    // Check if entirely denied command
    if (deniedCommandsAll.contains(command)) {
      return CscliValidationResult.denied(
        'Command "$command" is not allowed - all subcommands are destructive',
      );
    }

    // Check if command is in the denied list with specific subcommand
    if (deniedCommands[command]?.contains(second) ?? false) {
      return CscliValidationResult.denied(
        'Command "$command $second" is not allowed - it modifies system state',
      );
    }

    // Check if command is in the allowed list
    final allowedSubs = allowedCommands[command];
    if (allowedSubs == null) {
      return CscliValidationResult.denied(
        'Command "$command" is not in the allowed list. '
        'Only read-only commands are permitted: ${allowedCommands.keys.join(", ")}',
      );
    }

    // Without subcommands, the second word is an argument
    final subcommand = allowedSubs.isEmpty ? null : second;
    if (subcommand == null && !standaloneCommands.contains(command)) {
      final found =
          words.length > 1 ? ', not "${words[1].split('=').first}"' : '';
      return CscliValidationResult.denied(
        'Command "$command" requires a subcommand right after it$found. '
        'Allowed subcommands: ${allowedSubs.join(", ")}',
      );
    }
    if (subcommand != null && !allowedSubs.contains(subcommand)) {
      return CscliValidationResult.denied(
        'Subcommand "$subcommand" is not allowed for "$command". '
        'Allowed subcommands: ${allowedSubs.join(", ")}',
      );
    }

    final fullCommand = subcommand == null ? command : '$command $subcommand';
    final checked = checkOptions(
      words.sublist(subcommand == null ? 1 : 2),
      allowedOptions[fullCommand] ?? _common,
      refused: refusedOptions,
    );
    // cscli would read a word after the options as the subcommand
    if (subcommand == null &&
        allowedSubs.isNotEmpty &&
        checked.operands.isNotEmpty) {
      return CscliValidationResult.denied(
        'The word "${checked.operands.first}" is not allowed: a subcommand '
        'of "$command" comes right after it',
      );
    }
    return CscliValidationResult.allowed(ParsedCscliCommand._(
      command: command,
      subcommand: subcommand,
      checkedOptions: checked.options,
      arguments: checked.operands,
    ));
  }

  /// Convenience method to check if a command string is allowed
  static bool isAllowed(String input) {
    return validate(input).isAllowed;
  }

  /// The shell command for [parsed], with every word quoted. This, and not
  /// the text of the caller, is what runs on a node.
  static String buildCommand(ParsedCscliCommand parsed) => shellCommand([
        // cscli typically needs sudo
        'sudo',
        'cscli',
        parsed.command,
        if (parsed.subcommand != null) parsed.subcommand!,
        ...parsed.options,
        ...parsed.arguments,
      ]);
}
