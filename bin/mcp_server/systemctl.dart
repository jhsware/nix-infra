import 'package:mcp_dart/mcp_dart.dart';
import 'node_command_tool.dart';
import 'utils/systemctl_command_parser.dart';

class SystemCtl extends NodeCommandTool {
  static const description = 'Query systemd unit status and information (read-only commands only).';

  static const Map<String, dynamic> inputSchemaProperties = {
    'target': {
      'type': 'string',
      'description':
          'Single node or comma separated list of nodes to run commands on.',
    },
    'options': {
      'type': 'string',
      'description': 'Options for systemctl call, by their full names, such as '
          '--type=service --state=failed, -p MainPID or --lines=50. '
          'Only options that choose what is shown are allowed.'
    },
    'command': {
      'type': 'string',
      'description': 'Command for systemctl call. Only read-only commands are allowed: '
          'status, show, cat, list-units, list-sockets, list-timers, '
          'list-jobs, list-unit-files, list-dependencies, list-machines, '
          'is-active, is-enabled, is-failed, is-system-running, get-default, show-environment'
    },
    'units': {
      'type': 'string',
      'description': 'Comma separated list of units to inspect'
    },
  };

  SystemCtl({
    required super.workingDir,
    required super.sshKeyName,
    required super.provider,
    super.sshConnectTimeout,
    super.commandLimits,
    super.runRemote,
  });

  @override
  Future<CallToolResult> callback({args, extra}) async {
    final validation = SystemctlCommandParser.validate(joinFields([
      args?['command'] as String?,
      (args?['units'] as String?)?.replaceAll(',', ' '),
      args?['options'] as String?,
    ]));
    final parsed = validation.parsedCommand;
    if (parsed == null) {
      return errorResult('Command not allowed - ${validation.reason}');
    }
    return runOnTargets(
        args?['target'], SystemctlCommandParser.buildCommand(parsed));
  }
}
