import 'package:mcp_dart/mcp_dart.dart';
import '../commands/etcd.dart';
import 'node_command_tool.dart';
import 'utils/etcd_command_parser.dart';

class ControlPlaneEtcd extends NodeCommandTool {
  static const description =
      'Query the etcd backend of the cluster control plane (read-only operations only).';

  static const _defaultTarget = 'etcd001';

  static const Map<String, dynamic> inputSchemaProperties = {
    'target': {
      'type': 'string',
      'description': 'Control node to connect to.',
      'default': _defaultTarget,
    },
    'query': {
      'type': 'string',
      'description': 'Run etcd queries using v3 API. Only read-only commands are allowed: '
          'get, member list, endpoint health/status/hashkv, alarm list, '
          'user get/list, role get/list, version. '
          'The connection options (--endpoints, --cacert, --user, ...) are set '
          'by nix-infra and not allowed.'
    },
  };

  ControlPlaneEtcd({
    required super.workingDir,
    required super.sshKeyName,
    required super.provider,
    super.sshConnectTimeout,
    super.commandLimits,
    super.runRemote,
  });

  @override
  Future<CallToolResult> callback({args, extra}) async {
    final query = args?['query'] as String?;
    if (query == null || query.trim().isEmpty) {
      return errorResult('No query provided');
    }

    final validation = EtcdCommandParser.validate(query);
    final parsed = validation.parsedCommand;
    if (parsed == null) {
      return errorResult('Command not allowed - ${validation.reason}');
    }

    final names = targetNames(args?['target'] ?? _defaultTarget);
    if (names.length != 1) {
      return errorResult('Name one control node as target');
    }
    final nodes = await provider.getServers(only: names);
    if (nodes.isEmpty) {
      return errorResult('Target node "${names.single}" not found');
    }

    final outp = await runEtcdCtlCommand(
        workingDir, EtcdCommandParser.buildCommand(parsed), nodes.first,
        connectTimeout: sshConnectTimeout,
        runTimeout: commandLimits.timeout,
        maxOutputBytes: commandLimits.maxOutputBytes,
        runRemote: runRemote);
    return textResult(outp.join('\n'));
  }
}
