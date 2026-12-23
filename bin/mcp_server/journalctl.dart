import 'package:mcp_dart/mcp_dart.dart';
import 'node_command_tool.dart';
import 'utils/journalctl_command_parser.dart';

class JournalCtl extends NodeCommandTool {
  static const description = 'Query systemd journal logs (read-only operations only).';

  static const Map<String, dynamic> inputSchemaProperties = {
    'target': {
      'type': 'string',
      'description':
          'Single node or comma separated list of nodes to run commands on.',
    },
    'options': {
      'type': 'string',
      'description': 'Options for journalctl call. Common options: '
          '-u/--unit (filter by unit), -n/--lines (number of lines, '
          'default ${JournalctlCommandParser.defaultLines}), '
          '-p/--priority (filter by priority), '
          '-S/--since (since time), -U/--until (until time), '
          '-g/--grep (filter by text), '
          '-b/--boot (specific boot), -o/--output (output format), '
          '-r/--reverse, -k/--dmesg (kernel messages). '
          'Write a value as its own word (-n 50, not -n50) and quote it when '
          'it has blanks. --follow is not allowed.'
    },
    'matches': {
      'type': 'string', 
      'description': 'Field matches for journalctl (e.g., _SYSTEMD_UNIT=nginx.service, SYSLOG_IDENTIFIER=sudo)'
    },
  };

  JournalCtl({
    required super.workingDir,
    required super.sshKeyName,
    required super.provider,
    super.sshConnectTimeout,
    super.commandLimits,
    super.runRemote,
  });

  @override
  Future<CallToolResult> callback({args, extra}) async {
    final validation = JournalctlCommandParser.validate(joinFields([
      args?['options'] as String?,
      args?['matches'] as String?,
    ]));
    final parsed = validation.parsedCommand;
    if (parsed == null) {
      return errorResult('Command not allowed - ${validation.reason}');
    }
    return runOnTargets(
        args?['target'], JournalctlCommandParser.buildCommand(parsed));
  }
}
