import 'package:mcp_dart/mcp_dart.dart';
import 'node_command_tool.dart';
import 'utils/cscli_command_parser.dart';

class Cscli extends NodeCommandTool {
  static const description =
      'Query CrowdSec state and information (read-only commands only). '
      'Uses cscli to inspect decisions, alerts, metrics, bouncers, machines, '
      'hub items, parsers, scenarios, collections, and config.';

  static const Map<String, dynamic> inputSchemaProperties = {
    'target': {
      'type': 'string',
      'description':
          'Single node or comma separated list of nodes to run commands on.',
    },
    'command': {
      'type': 'string',
      'description':
          'Primary cscli command. Only read-only commands are allowed: '
              'decisions, alerts, metrics, hub, bouncers, machines, lapi, capi, '
              'explain, parsers, scenarios, postoverflows, collections, config',
    },
    'subcommand': {
      'type': 'string',
      'description':
          'Subcommand for the cscli command (e.g., list, inspect, status, show). '
              'Some commands like metrics and explain do not need a subcommand.',
    },
    'options': {
      'type': 'string',
      'description':
          'Additional options for the cscli call (e.g., --output json, --limit 50, --since 24h), '
              'and arguments such as an alert id',
    },
  };

  Cscli({
    required super.workingDir,
    required super.sshKeyName,
    required super.provider,
    super.sshConnectTimeout,
    super.commandLimits,
    super.runRemote,
  });

  @override
  Future<CallToolResult> callback({args, extra}) async {
    final validation = CscliCommandParser.validate(joinFields([
      args?['command'] as String?,
      args?['subcommand'] as String?,
      args?['options'] as String?,
    ]));
    final parsed = validation.parsedCommand;
    if (parsed == null) {
      return errorResult('Command not allowed - ${validation.reason}');
    }
    return runOnTargets(
        args?['target'], CscliCommandParser.buildCommand(parsed));
  }
}
