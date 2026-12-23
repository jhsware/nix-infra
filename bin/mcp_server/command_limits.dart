import 'dart:io';

/// How long a command of an MCP tool may run on a node, and how much of its
/// output is returned, for each node.
class CommandLimits {
  const CommandLimits({
    this.timeout = const Duration(seconds: 60),
    this.maxOutputBytes = 1024 * 1024,
  });

  /// `--command-timeout=<seconds>`
  final Duration timeout;

  /// `--max-output=<bytes>`
  final int maxOutputBytes;
}

const _timeoutFlag = '--command-timeout=';
const _maxOutputFlag = '--max-output=';

/// The limits that the start arguments of an MCP server give. Throws a
/// [FormatException] when a value is not a positive whole number.
CommandLimits commandLimitsOf(List<String> arguments) {
  var limits = const CommandLimits();
  for (final arg in arguments) {
    if (arg.startsWith(_timeoutFlag)) {
      limits = CommandLimits(
        timeout: Duration(seconds: _positiveNumber(arg, _timeoutFlag)),
        maxOutputBytes: limits.maxOutputBytes,
      );
    } else if (arg.startsWith(_maxOutputFlag)) {
      limits = CommandLimits(
        timeout: limits.timeout,
        maxOutputBytes: _positiveNumber(arg, _maxOutputFlag),
      );
    }
  }
  return limits;
}

/// [commandLimitsOf], or `ERROR! <text>` on stderr and exit code 2.
CommandLimits commandLimitsOrExit(List<String> arguments) {
  try {
    return commandLimitsOf(arguments);
  } on FormatException catch (e) {
    stderr.writeln('ERROR! ${e.message}');
    exit(2);
  }
}

int _positiveNumber(String arg, String flag) {
  final value = arg.substring(flag.length);
  if (!RegExp(r'^0*[1-9][0-9]{0,8}$').hasMatch(value)) {
    throw FormatException('$flag"$value": the value must be a whole number '
        'from 1 to 999999999');
  }
  return int.parse(value);
}
