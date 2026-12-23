import 'dart:io';
import 'package:dotenv/dotenv.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:nix_infra/providers/providers.dart';
import 'mcp_server/command_limits.dart';
import 'mcp_server/remote_command.dart';
import 'mcp_server/available_nodes.dart';
import 'mcp_server/etcd.dart';
import 'mcp_server/filesystem.dart';
import 'mcp_server/journalctl.dart';
import 'mcp_server/systemctl.dart';
import 'mcp_server/system_stats.dart';
import 'mcp_server/file_upload.dart';
import 'mcp_server/server_keys.dart';
import 'mcp_server/utils/call_log.dart';
import 'mcp_server/utils/remote_path.dart';
import 'mcp_server/utils/stdio_server.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/known_hosts.dart';

void main(List<String> arguments) =>
    runMcpServer((transport) => _start(arguments, transport));

Future<void> _start(
    List<String> arguments, StdioServerTransport transport) async {
  // Only machines whose host key the user has recorded. No option changes it.
  hostKeyMode = HostKeyMode.strict;

  String? projectDir;
  String? dotEnvFile; // null: <workingDir>/.env, which may be missing
  int sshTimeoutSeconds = 10;

  // Parse arguments
  for (final arg in arguments) {
    if (arg.startsWith('--project-dir=')) {
      projectDir = arg.substring('--project-dir='.length);
    }
    if (arg.startsWith('--env=')) {
      dotEnvFile = arg.substring('--env='.length);
    }
    if (arg.startsWith('--ssh-timeout=')) {
      sshTimeoutSeconds =
          int.tryParse(arg.substring('--ssh-timeout='.length)) ?? 10;
    }
  }

  // Timeout for establishing SSH connections from MCP tools: it bounds the
  // TCP connect, the SSH handshake and the login, each of them. Short by
  // default (10s) so unreachable servers fail fast. Increase with
  // --ssh-timeout=<seconds> when on a poor internet connection.
  final sshConnectTimeout = Duration(seconds: sshTimeoutSeconds);

  // How long a command of a tool may run on a node, and how much it may
  // print: --command-timeout=<seconds> and --max-output=<bytes>.
  final commandLimits = commandLimitsOrExit(arguments);

  // The folder on a node that file-upload writes to: --upload-root=<path>.
  final uploadRoot = uploadRootOrExit(arguments);

  // One line for each tool call, on stderr and in the file of
  // --call-log=<file>.
  final callLog = callLogOrExit("nix-infra-cluster-mcp", arguments);

  late final Directory workingDir;
  try {
    workingDir = await getWorkingDirectory(projectDir ?? Directory.current.path);
  } catch (e) {
    stderr.writeln('ERROR! $e');
    exit(2);
  }

  late final DotEnv env;
  try {
    env = await loadEnv(dotEnvFile, workingDir);
  } catch (e) {
    stderr.writeln('ERROR! ${'$e'.replaceFirst(RegExp('^Exception: '), '')}');
    exit(2);
  }

  // SSH_KEY, or a key map (SSH_KEY_MAP_PATH) with SSH_AUTH_SOCK.
  final keys = mcpKeySettingsOrExit(env, workingDir);
  final sshKeyName = keys.sshKeyName;

  // The file tools refuse these files under any name.
  final refusedFiles = [
    envFilePath(dotEnvFile, workingDir),
    ?keys.keyMapPath,
  ];

  // Use ProviderFactory to create the appropriate provider
  late final InfrastructureProvider provider;
  try {
    provider = await ProviderFactory.autoDetect(
      workingDir: workingDir,
      env: env,
      sshKeyName: sshKeyName,
      sshKeyMapPath: keys.keyMapPath,
      sshAgentSocket: keys.agentSocket,
    );
  } catch (e) {
    stderr.writeln('ERROR! $e');
    exit(2);
  }

  McpServer server = McpServer(
    Implementation(name: "nix-infra-cluster-mcp", version: "0.1.0"),
    options: ServerOptions(
      capabilities: ServerCapabilities(
        resources: ServerCapabilitiesResources(),
        tools: ServerCapabilitiesTools(),
      ),
    ),
  );

  // *** RemoteCommand ***

  final remoteCommand = RemoteCommand(
    workingDir: workingDir,
    sshKeyName: sshKeyName,
    provider: provider,
    sshConnectTimeout: sshConnectTimeout,
    commandLimits: commandLimits,
  );

  server.tool(
    "remote-command",
    description: RemoteCommand.description,
    inputSchemaProperties: RemoteCommand.inputSchemaProperties,
    callback: callLog.wrap("remote-command", remoteCommand.callback),
  );

  // *** ListAvailableNodes ***

  final listClusterNodes = ListAvailableNodes(
    workingDir: workingDir,
    sshKeyName: sshKeyName,
    provider: provider,
  );

  server.tool(
    "list-available-nodes",
    description: ListAvailableNodes.description,
    inputSchemaProperties: ListAvailableNodes.inputSchemaProperties,
    callback: callLog.wrap("list-available-nodes", listClusterNodes.callback),
  );

  // *** ControlPlaneEtcd ***

  final controlPlaneEtcd = ControlPlaneEtcd(
    workingDir: workingDir,
    sshKeyName: sshKeyName,
    provider: provider,
    sshConnectTimeout: sshConnectTimeout,
    commandLimits: commandLimits,
  );

  server.tool(
    "etcd",
    description: ControlPlaneEtcd.description,
    inputSchemaProperties: ControlPlaneEtcd.inputSchemaProperties,
    callback: callLog.wrap("etcd", controlPlaneEtcd.callback),
  );

  // *** JournalCtl ***

  final journalCtl = JournalCtl(
    workingDir: workingDir,
    sshKeyName: sshKeyName,
    provider: provider,
    sshConnectTimeout: sshConnectTimeout,
    commandLimits: commandLimits,
  );

  server.tool(
    "journalctl",
    description: JournalCtl.description,
    inputSchemaProperties: JournalCtl.inputSchemaProperties,
    callback: callLog.wrap("journalctl", journalCtl.callback),
  );

  // *** SystemCtl ***

  final systemCtl = SystemCtl(
    workingDir: workingDir,
    sshKeyName: sshKeyName,
    provider: provider,
    sshConnectTimeout: sshConnectTimeout,
    commandLimits: commandLimits,
  );

  server.tool(
    "systemctl",
    description: SystemCtl.description,
    inputSchemaProperties: SystemCtl.inputSchemaProperties,
    callback: callLog.wrap("systemctl", systemCtl.callback),
  );

  // *** Filesystem ***

  final filesystem = FileSystem(
    workingDir: workingDir,
    sshKeyName: sshKeyName,
    provider: provider,
    allowedPaths: [
      "${workingDir.absolute.path}/__test__",
      "${workingDir.absolute.path}/app_modules",
      "${workingDir.absolute.path}/modules",
      "${workingDir.absolute.path}/node_types",
      "${workingDir.absolute.path}/nodes",
      "${workingDir.absolute.path}/cli",
      "${workingDir.absolute.path}/configuration.nix",
      "${workingDir.absolute.path}/flake.nix",
    ],
    refusedFiles: refusedFiles,
  );

  server.tool(
    "configuration-files",
    description: FileSystem.description,
    inputSchemaProperties: FileSystem.inputSchemaProperties,
    callback: callLog.wrap("configuration-files", filesystem.callback),
  );

  // *** SystemStats ***

  final systemStats = SystemStats(
    workingDir: workingDir,
    sshKeyName: sshKeyName,
    provider: provider,
    sshConnectTimeout: sshConnectTimeout,
    commandLimits: commandLimits,
  );

  server.tool(
    "system-stats",
    description: SystemStats.description,
    inputSchemaProperties: SystemStats.inputSchemaProperties,
    callback: callLog.wrap("system-stats", systemStats.callback),
  );

  // *** FileUpload ***

  final fileUpload = FileUpload(
    workingDir: workingDir,
    sshKeyName: sshKeyName,
    provider: provider,
    sshConnectTimeout: sshConnectTimeout,
    uploadRoot: uploadRoot,
    refusedFiles: refusedFiles,
  );

  server.tool(
    "file-upload",
    description: fileUpload.description,
    inputSchemaProperties: fileUpload.inputSchemaProperties,
    callback: callLog.wrap("file-upload", fileUpload.callback),
  );

  await server.connect(transport);
}
