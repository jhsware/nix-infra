import 'package:mcp_dart/mcp_dart.dart';
import 'package:nix_infra/ssh.dart';
import 'mcp_tool.dart';
import 'utils/call_log.dart';

/// An MCP tool that runs one command, built from checked parts, on nodes.
///
/// A subclass joins the fields of the caller ([joinFields]) only to check
/// them with its command parser. What it runs is the result of
/// `buildCommand` of that parser, never the fields.
abstract class NodeCommandTool extends McpTool {
  NodeCommandTool({
    required super.workingDir,
    required super.sshKeyName,
    required super.provider,
    super.sshConnectTimeout,
    super.commandLimits,
    this.runRemote = runCommandOverSsh,
  });

  /// Runs a command on a node; a test passes a function that records it.
  final RemoteCommandRunner runRemote;

  /// Runs [command] on the nodes that [target] names.
  Future<CallToolResult> runOnTargets(Object? target, String command) async {
    final names = targetNames(target);
    if (names.isEmpty) return errorResult(noTargetMessage);

    final nodes = await provider.getServers(only: names);
    if (nodes.isEmpty) {
      return errorResult('No nodes found matching "${names.join(',')}"');
    }

    final outputs = await Future.wait(nodes.map((node) => runRemote(
        workingDir, node, command,
        connectTimeout: sshConnectTimeout,
        runTimeout: commandLimits.timeout,
        maxOutputBytes: commandLimits.maxOutputBytes)));
    return textResult(outputs.join('\n'));
  }
}

const noTargetMessage = 'No target given: name one or more nodes, separated '
    'by commas';

/// The node names in the comma separated list [target], without blanks around
/// them and without empty ones.
List<String> targetNames(Object? target) => [
      for (final name in '${target ?? ''}'.split(','))
        if (name.trim().isNotEmpty) name.trim(),
    ];

/// The given [fields] of a call as one text for a command parser.
String joinFields(List<String?> fields) =>
    fields.nonNulls.where((field) => field.isNotEmpty).join(' ');

CallToolResult textResult(String text) =>
    CallToolResult.fromContent(content: [TextContent(text: text)]);

CallToolResult errorResult(String message) => CallToolResult.fromContent(
      content: [TextContent(text: 'Error: $message')],
      isError: true,
    );

/// The answer to a command that the rules of its tool refuse.
CallToolResult notAllowedResult(String? reason) {
  reportRefusal();
  return errorResult('Command not allowed - $reason');
}
