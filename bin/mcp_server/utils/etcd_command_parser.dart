import 'strict_command.dart';

/// An etcdctl command that [EtcdCommandParser.validate] accepted
class ParsedEtcdCommand {
  final String command;
  final String? subcommand;
  final List<String> arguments;
  final List<CheckedOption> checkedOptions;

  // Private: only a checked command can reach buildCommand
  ParsedEtcdCommand._({
    required this.command,
    required this.subcommand,
    required this.arguments,
    required this.checkedOptions,
  });

  /// The options as words for etcdctl
  List<String> get options => [for (final o in checkedOptions) ...o.words];

  /// Returns the full command string (command + subcommand if present)
  String get fullCommand {
    if (subcommand != null) {
      return '$command $subcommand';
    }
    return command;
  }

  @override
  String toString() {
    return 'ParsedEtcdCommand(command: $command, subcommand: $subcommand, '
        'arguments: $arguments, options: $options)';
  }
}

/// Result of etcdctl command validation
class EtcdValidationResult {
  final bool isAllowed;
  final String? reason;
  final ParsedEtcdCommand? parsedCommand;

  EtcdValidationResult.allowed(this.parsedCommand)
      : isAllowed = true,
        reason = null;

  EtcdValidationResult.denied(this.reason)
      : isAllowed = false,
        parsedCommand = null;

  @override
  String toString() {
    if (isAllowed) {
      return 'EtcdValidationResult(allowed: $parsedCommand)';
    }
    return 'EtcdValidationResult(denied: $reason)';
  }
}

/// Parser and validator for etcdctl commands
/// Only allows read-only, non-destructive commands
class EtcdCommandParser {
  /// Commands that are safe (read-only operations)
  /// Format: 'command' for single commands, 'command subcommand' for two-word commands
  static const Set<String> allowedCommands = {
    // Key-value read operations
    'get',

    // Cluster membership queries
    'member list',

    // Endpoint queries
    'endpoint health',
    'endpoint status',
    'endpoint hashkv',

    // Alarm queries (list only)
    'alarm list',

    // User queries (read-only)
    'user get',
    'user list',

    // Role queries (read-only)
    'role get',
    'role list',

    // Version info
    'version',
  };

  /// Commands that are explicitly denied (write/destructive operations)
  static const Set<String> deniedCommands = {
    // Key-value write operations
    'put',
    'del',
    'txn', // Transactions can write

    // Compaction (modifies data)
    'compaction',

    // Lease operations (can affect data TTL)
    'lease grant',
    'lease revoke',
    'lease keep-alive',
    'lease timetolive',
    'lease list',

    // Cluster membership modifications
    'member add',
    'member remove',
    'member update',
    'member promote',

    // Snapshot operations
    'snapshot save',
    'snapshot restore',
    'snapshot status', // Could be allowed but grouping with snapshot

    // Alarm modifications
    'alarm disarm',

    // Defragmentation (modifies storage)
    'defrag',

    // Authentication modifications
    'auth enable',
    'auth disable',
    'auth status', // Could be allowed but grouping with auth

    // User modifications
    'user add',
    'user delete',
    'user passwd',
    'user grant-role',
    'user revoke-role',

    // Role modifications
    'role add',
    'role delete',
    'role grant-permission',
    'role revoke-permission',

    // Leadership operations
    'move-leader',
    'elect',

    // Locking (can block operations)
    'lock',

    // Mirroring
    'make-mirror',

    // Performance checks (write test data)
    'check perf',
    'check datascale',
  };

  /// The options that a caller may use: they choose what is shown and how.
  ///
  /// The connection, the certificates and the timeouts are set by
  /// `runEtcdCtlCommand`.
  static const List<OptionSpec> allowedOptions = [
    // Output formatting
    OptionSpec.value(['-w', '--write-out']),
    OptionSpec.flag(['--hex']),
    OptionSpec.flag(['--print-value-only']),

    // Which keys
    OptionSpec.flag(['--prefix']),
    OptionSpec.flag(['--from-key']),
    OptionSpec.flag(['--keys-only']),
    OptionSpec.flag(['--count-only']),
    OptionSpec.value(['--limit'], pattern: r'\d+'),
    OptionSpec.value(['--rev'], pattern: r'\d+'),
    OptionSpec.value(['--consistency']),
    OptionSpec.value(['--order']),
    OptionSpec.value(['--sort-by']),

    // endpoint: every member of the cluster
    OptionSpec.flag(['--cluster']),

    // user get: the permissions of the roles
    OptionSpec.flag(['--detail']),

    OptionSpec.flag(['-h', '--help']),
  ];

  static const _otherAddress =
      'the node would show its certificate to an address of the caller\'s '
      'choice';
  static const _fixedConnection = 'nix-infra sets the connection and the login';

  /// Why some options are not in [allowedOptions].
  static const Map<String, String> refusedOptions = {
    '--endpoints': _otherAddress,
    '--discovery-srv': _otherAddress,
    '--discovery-srv-name': _otherAddress,
    '--user': _fixedConnection,
    '--password': _fixedConnection,
    '--cacert': _fixedConnection,
    '--cert': _fixedConnection,
    '--key': _fixedConnection,
    '--insecure-discovery': _fixedConnection,
    '--insecure-skip-tls-verify': _fixedConnection,
    '--insecure-transport': _fixedConnection,
  };

  /// Commands that have subcommands
  static const Set<String> commandsWithSubcommands = {
    'member',
    'endpoint',
    'alarm',
    'user',
    'role',
    'lease',
    'snapshot',
    'auth',
    'check',
  };

  /// Parses and validates an etcdctl command string
  /// Returns a validation result indicating if the command is allowed
  static EtcdValidationResult validate(String input) {
    try {
      final words = splitStrict(input);
      if (words.isEmpty) {
        return EtcdValidationResult.denied('Empty command');
      }
      final checked =
          checkOptions(words, allowedOptions, refused: refusedOptions);
      return _validateOperands(checked);
    } on StrictCommandException catch (e) {
      return EtcdValidationResult.denied(e.reason);
    }
  }

  static EtcdValidationResult _validateOperands(CheckedWords checked) {
    final operands = checked.operands;
    if (operands.isEmpty) {
      return EtcdValidationResult.denied('No command specified');
    }

    final command = operands.first.toLowerCase();
    final hasSubcommand = commandsWithSubcommands.contains(command);
    final subcommand = hasSubcommand && operands.length > 1
        ? operands[1].toLowerCase()
        : null;
    final fullCommand = subcommand == null ? command : '$command $subcommand';
    final arguments = operands.sublist(subcommand == null ? 1 : 2);

    if (command == 'watch') {
      return EtcdValidationResult.denied(
        'Command "watch" is not allowed - it does not end, and it can start '
        'a program',
      );
    }

    // First check if explicitly denied
    if (deniedCommands.contains(fullCommand)) {
      return EtcdValidationResult.denied(
        'Command "$fullCommand" is not allowed - it modifies data or cluster state',
      );
    }

    // Check if command requires a subcommand
    if (hasSubcommand && subcommand == null) {
      return EtcdValidationResult.denied(
        'Command "$command" requires a subcommand',
      );
    }

    // Unknown command - deny by default for safety
    if (!allowedCommands.contains(fullCommand)) {
      return EtcdValidationResult.denied(
        'Command "$fullCommand" is not in the allowed list. '
        'Only read-only commands are permitted: ${allowedCommands.join(", ")}',
      );
    }

    if (command == 'get' && arguments.any((key) => key.contains('..'))) {
      return EtcdValidationResult.denied(
        'Path traversal ("..") is not allowed in key names',
      );
    }

    return EtcdValidationResult.allowed(ParsedEtcdCommand._(
      command: command,
      subcommand: subcommand,
      arguments: arguments,
      checkedOptions: checked.options,
    ));
  }

  /// Convenience method to check if a command string is allowed
  static bool isAllowed(String input) {
    return validate(input).isAllowed;
  }

  /// The arguments of etcdctl for [parsed]. `runEtcdCtlCommand` quotes each
  /// of them; the text of the caller is not sent to a node.
  static List<String> buildCommand(ParsedEtcdCommand parsed) => [
        parsed.command,
        if (parsed.subcommand != null) parsed.subcommand!,
        ...parsed.options,
        ...parsed.arguments,
      ];
}
