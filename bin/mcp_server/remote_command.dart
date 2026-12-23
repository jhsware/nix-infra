import 'package:mcp_dart/mcp_dart.dart';
import 'node_command_tool.dart';
import 'utils/remote_command_builder.dart';
import 'utils/remote_command_rules.dart';
import 'utils/strict_command.dart';

class RemoteCommand extends NodeCommandTool {
  static final description =
      'Runs a read-only diagnostic command on nodes over SSH and returns its '
      'output. '
      'Allowed programs: ${remoteCommandPrograms.join(', ')}. '
      'A pipe (|) between them works. Other shell syntax (; && & > \$ '
      'backticks, parentheses, wildcards, line breaks) is refused: make a '
      'separate call for each command. '
      'cat and tail read files below ${readableFolders.join(' and ')}, and '
      '${readableFiles.join(', ')}. '
      'Each program accepts only options that read; an error names what is '
      'refused and what is allowed. '
      'ping needs -c, top needs -b -n, and vmstat, iostat and mpstat take '
      '"<delay> <count>".';

  static const Map<String, dynamic> inputSchemaProperties = {
    'target': {
      'type': 'string',
      'description':
          'Single node or comma separated list of nodes to run commands on.',
    },
    'command': {
      'type': 'string',
      'description': 'The command, such as "df -h" or "ps aux | tail -n 5". '
          'Write the value of a short option as its own word (-n 5, not -n5).',
    },
  };

  RemoteCommand({
    required super.workingDir,
    required super.sshKeyName,
    required super.provider,
    super.sshConnectTimeout,
    super.commandLimits,
    super.runRemote,
  });

  @override
  Future<CallToolResult> callback({args, extra}) async {
    final String command;
    try {
      command = buildRemoteCommand(args?['command'] as String? ?? '');
    } on StrictCommandException catch (e) {
      return errorResult('Command not allowed - ${e.reason}');
    }
    return runOnTargets(args?['target'], command);
  }
}
