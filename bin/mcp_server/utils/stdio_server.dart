import 'dart:async';
import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';

/// Runs [start], the start of an MCP server, so that only the protocol
/// reaches the stdout of this process.
///
/// A client reads JSON-RPC from stdout, and one other line there breaks the
/// connection. So in [start], and in everything that it starts, `stdout` is
/// stderr and `print` writes to stderr: the progress of a connection
/// (lib/ssh.dart), `echo` (lib/helpers.dart), and what mcp_dart prints about
/// an exception. Only the transport given to [start] holds the real stdout.
Future<void> runMcpServer(
    Future<void> Function(StdioServerTransport transport) start) {
  final transport = StdioServerTransport();
  // A client may close stderr. That must not end the server.
  unawaited(stderr.done.catchError((_) {}));
  return IOOverrides.runZoned(
    () => runZoned(
      () => start(transport),
      zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => stderr.writeln(line)),
    ),
    stdout: () => stderr,
  );
}
