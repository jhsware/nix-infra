import 'package:nix_infra/escape.dart';

import 'strict_command.dart';

/// A systemctl command that [SystemctlCommandParser.validate] accepted
class ParsedSystemctlCommand {
  final String? command;
  final List<String> units;
  final List<CheckedOption> checkedOptions;

  // Private: only a checked command can reach buildCommand
  ParsedSystemctlCommand._({
    required this.command,
    required this.units,
    required this.checkedOptions,
  });

  /// The options as words for systemctl
  List<String> get options => [for (final o in checkedOptions) ...o.words];

  @override
  String toString() {
    return 'ParsedSystemctlCommand(command: $command, units: $units, options: $options)';
  }
}

/// Result of systemctl command validation
class SystemctlValidationResult {
  final bool isAllowed;
  final String? reason;
  final ParsedSystemctlCommand? parsedCommand;

  SystemctlValidationResult.allowed(this.parsedCommand)
      : isAllowed = true,
        reason = null;

  SystemctlValidationResult.denied(this.reason)
      : isAllowed = false,
        parsedCommand = null;

  @override
  String toString() {
    if (isAllowed) {
      return 'SystemctlValidationResult(allowed: $parsedCommand)';
    }
    return 'SystemctlValidationResult(denied: $reason)';
  }
}

/// Parser and validator for systemctl commands
/// Only allows read-only, non-destructive commands
class SystemctlCommandParser {
  /// Commands that are safe (read-only, query-only operations)
  static const Set<String> allowedCommands = {
    // Query commands (not `help`: it starts `man`, also with --no-pager)
    'status',
    'show',
    'cat',

    // List commands
    'list-units',
    'list-sockets',
    'list-timers',
    'list-jobs',
    'list-unit-files',
    'list-dependencies',
    'list-machines',

    // Check commands
    'is-active',
    'is-enabled',
    'is-failed',
    'is-system-running',

    // Other safe commands
    'get-default',
    'show-environment',
  };

  /// Commands that are explicitly denied (destructive operations)
  static const Set<String> deniedCommands = {
    // Service lifecycle commands
    'start',
    'stop',
    'restart',
    'reload',
    'reload-or-restart',
    'try-restart',
    'try-reload-or-restart',
    'condrestart',
    'force-reload',

    // Kill/clean commands
    'kill',
    'clean',
    'reset-failed',

    // Enable/disable commands
    'enable',
    'disable',
    'reenable',
    'preset',
    'preset-all',
    'mask',
    'unmask',
    'link',
    'revert',
    'add-wants',
    'add-requires',

    // Edit/modify commands
    'edit',
    'set-default',
    'set-property',

    // Daemon commands
    'daemon-reload',
    'daemon-reexec',

    // System state commands
    'isolate',
    'default',
    'rescue',
    'emergency',
    'halt',
    'poweroff',
    'reboot',
    'kexec',
    'exit',
    'switch-root',
    'suspend',
    'hibernate',
    'hybrid-sleep',
    'suspend-then-hibernate',

    // Job control
    'cancel',

    // Environment manipulation
    'import-environment',
    'set-environment',
    'unset-environment',

    // Mount operations
    'bind',
    'mount-image',

    // Logging config (can affect system behavior)
    'log-level',
    'log-target',
    'service-watchdogs',
  };

  /// The options that a caller may use: they choose what is shown and how.
  static const List<OptionSpec> allowedOptions = [
    // Which units
    OptionSpec.value(['-t', '--type']),
    OptionSpec.value(['--state']),
    OptionSpec.flag(['--failed']),
    OptionSpec.flag(['-a', '--all']),
    OptionSpec.flag(['-r', '--recursive']),
    OptionSpec.flag(['--reverse']),
    OptionSpec.flag(['--after']),
    OptionSpec.flag(['--before']),
    OptionSpec.flag(['--with-dependencies']),
    OptionSpec.flag(['--user']),
    OptionSpec.flag(['--system']),
    OptionSpec.flag(['--global']),

    // What is shown of them
    OptionSpec.value(['-p', '--property']),
    OptionSpec.value(['-P']),
    OptionSpec.flag(['--value']),
    OptionSpec.flag(['--show-types']),
    OptionSpec.value(['-n', '--lines'], pattern: r'\d+'),

    // Output
    OptionSpec.value(['-o', '--output']),
    OptionSpec.value(['--timestamp']),
    OptionSpec.flag(['-l', '--full']),
    OptionSpec.flag(['--plain']),
    OptionSpec.value(['--legend']),
    OptionSpec.flag(['--no-legend']),
    OptionSpec.flag(['--no-pager']),
    OptionSpec.flag(['-q', '--quiet']),
    OptionSpec.flag(['--no-warn']),

    OptionSpec.flag(['-h', '--help']),
    OptionSpec.flag(['--version']),
  ];

  static const _otherMachine = 'it reaches another machine; use "target"';
  static const _otherFileSystem = 'it reads another file system';

  /// Why some options are not in [allowedOptions].
  static const Map<String, String> refusedOptions = {
    '-H': _otherMachine,
    '--host': _otherMachine,
    '-M': _otherMachine,
    '--machine': _otherMachine,
    '--root': _otherFileSystem,
    '--image': _otherFileSystem,
  };

  /// A unit name, or a pattern for unit names (`*`, `?`), which systemd reads
  /// itself.
  static final _unitPattern = RegExp(r'^[a-zA-Z0-9._@:\-*?]+$');

  /// Parses and validates a systemctl command string
  /// Returns a validation result indicating if the command is allowed
  static SystemctlValidationResult validate(String input) {
    try {
      final words = splitStrict(input);
      if (words.isEmpty) {
        return SystemctlValidationResult.denied('Empty command');
      }
      final checked =
          checkOptions(words, allowedOptions, refused: refusedOptions);
      return _validateOperands(checked);
    } on StrictCommandException catch (e) {
      return SystemctlValidationResult.denied(e.reason);
    }
  }

  static SystemctlValidationResult _validateOperands(CheckedWords checked) {
    // Without a command, systemctl defaults to list-units, which is safe
    final command = checked.operands.firstOrNull?.toLowerCase();
    final units = checked.operands.skip(1).toList();

    if (deniedCommands.contains(command)) {
      return SystemctlValidationResult.denied(
        'Command "$command" is not allowed - it modifies system state',
      );
    }

    // Unknown command - deny by default for safety
    if (command != null && !allowedCommands.contains(command)) {
      return SystemctlValidationResult.denied(
        'Command "$command" is not in the allowed list. '
        'Only read-only commands are permitted: ${allowedCommands.join(", ")}',
      );
    }

    for (final unit in units) {
      if (!_unitPattern.hasMatch(unit)) {
        return SystemctlValidationResult.denied(
          'Unit name "$unit" is not allowed. A unit name has letters, digits '
          'and . _ @ : -, and * and ? in a pattern',
        );
      }
    }

    return SystemctlValidationResult.allowed(ParsedSystemctlCommand._(
      command: command,
      units: units,
      checkedOptions: checked.options,
    ));
  }

  /// Convenience method to check if a command string is allowed
  static bool isAllowed(String input) {
    return validate(input).isAllowed;
  }

  /// The shell command for [parsed], with every word quoted. This, and not
  /// the text of the caller, is what runs on a node.
  static String buildCommand(ParsedSystemctlCommand parsed) => shellCommand([
        'systemctl',
        '--no-pager',
        if (parsed.command != null) parsed.command!,
        for (final option in parsed.checkedOptions)
          if (!option.isNamed('--no-pager')) ...option.words,
        ...parsed.units,
      ]);
}
