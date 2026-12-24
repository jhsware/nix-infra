import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:nix_infra/action_script.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/known_hosts.dart';
import 'package:nix_infra/local_process.dart';
import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/ssh_key_errors.dart';
import 'package:nix_infra/types.dart';
import 'package:dartssh2/dartssh2.dart';

final sshTimeoutDuration = Duration(milliseconds: 1000);

/// Hint appended to SSH connection errors for nodes that require a VPN
/// connection (the `vpn` field in servers.yaml). Lets a consuming agent
/// know it should ask the user to start the VPN and retry.
String vpnRequiredHint(ClusterNode node) => node.requiresVpn
    ? '\nNOTE: This node requires the VPN connection "${node.vpn}" to be '
        'active on this machine. If the server is unreachable, ask the user '
        'to start the VPN connection and retry.'
    : '';

/// The text of a failed SSH authentication to [node].
///
/// - An agent key ([AgentKeySource]): the machine does not accept the one
///   key of the agent that the key map gives it (design §7).
/// - Otherwise the text is the one nix-infra always gave.
String sshAuthenticationFailedMessage(ClusterNode node) {
  if (node.keySource case AgentKeySource(:final fingerprint)) {
    return NodeKeyNotAcceptedException(node.name, fingerprint).message;
  }
  return 'Failed to authenticate to server "${node.name}" at '
      '${node.ipAddr}:22\n'
      'Reason: SSH authentication failed - check SSH key permissions and '
      'configuration';
}

/// The text of [error] when it is about the key of [node]
/// ([nodeKeyErrorOf], design §7), else null. Its text names no path.
String? sshKeyErrorMessage(ClusterNode node, Object error) =>
    nodeKeyErrorOf(node, error)?.message;

/// Closes [sftp] and waits until the server has closed its channel.
///
/// An error of the close is ignored: the work on the channel is done, and in
/// a `catch` or `finally` the close must not hide the error being handled.
Future<void> closeSftpQuietly(SftpClient? sftp) async {
  if (sftp == null) return;
  try {
    await sftp.close();
  } catch (_) {
    // Ignored, see above.
  }
}

/// Closes [sftp] (when given) and then [sshClient], and waits for both.
///
/// An error of a close is ignored, as in [closeSftpQuietly]. Since dartssh2
/// 3.0 `SSHClient.close()` and `SftpClient.close()` return a `Future`; every
/// connection of nix-infra is closed through this function or
/// [closeSftpQuietly], so the closes are awaited and done in this order.
Future<void> closeSshQuietly(SSHClient? sshClient, {SftpClient? sftp}) async {
  await closeSftpQuietly(sftp);
  if (sshClient == null) return;
  try {
    await sshClient.close();
  } catch (_) {
    // Ignored, see above.
  }
}

/// Why an SSH connection, login or command failed, as far as the texts of
/// nix-infra tell the cases apart. See [classifySshError].
enum SshFailure {
  connectionRefused,
  timeout,
  authenticationFailed,
  noRouteToHost,
  networkUnreachable,
  other,
}

/// The kind of [error], an error of connecting to a machine over SSH,
/// logging in, or running a command there.
///
/// By the type of the error where one exists: [TimeoutException], the errno
/// of a [SocketException], the dartssh2 errors of the login
/// (`SSHAuthFailError`, `SSHAuthAbortError`, `SSHHandshakeError`) and of the
/// socket (`SSHSocketError`). dartssh2 has no type of its own for its
/// timeouts: they are an `SSHHandshakeError` and an `SSHAuthAbortError` with
/// a fixed message. Every other error is classified by its text, as
/// nix-infra always did, so the texts of a refused connection, a timeout and
/// a failed login did not change.
SshFailure classifySshError(Object error) => switch (error) {
      TimeoutException() => SshFailure.timeout,
      final SocketException e => _classifySocketException(e),
      final SSHSocketError e => classifySshError(e.error),
      SSHAuthFailError() => SshFailure.authenticationFailed,
      final SSHAuthAbortError e => _classifyAuthAbort(e),
      final SSHHandshakeError e => e.message == _dartssh2HandshakeTimeout
          ? SshFailure.timeout
          : _classifyText(e.toString()),
      _ => _classifyText(error.toString()),
    };

/// The messages of the timeouts of dartssh2 4.1 (`handshakeTimeout`,
/// `authTimeout` of `SSHClient`).
const _dartssh2HandshakeTimeout = 'Handshake timed out';
const _dartssh2AuthTimeout = 'Authentication timed out';

/// The reason of an `SSHAuthAbortError` when the connection ended because the
/// handshake failed: a handshake error, a host key that does not verify, or
/// an internal error (dartssh2 4 reports "No matching key exchange
/// algorithm", the case of a server that offers only algorithms that
/// dartssh2 4 no longer offers, as an `SSHInternalError`).
Object? _handshakeFailure(SSHAuthAbortError error) {
  final reason = error.reason;
  return reason is SSHHandshakeError ||
          reason is SSHHostkeyError ||
          reason is SSHInternalError
      ? reason
      : null;
}

SshFailure _classifyAuthAbort(SSHAuthAbortError error) {
  if (error.message == _dartssh2AuthTimeout) return SshFailure.timeout;
  // The connection ended during the handshake: that error tells why.
  final handshakeFailure = _handshakeFailure(error);
  if (handshakeFailure != null) return classifySshError(handshakeFailure);
  // The connection ended before the login was done. nix-infra always called
  // this a failed authentication (the text of the error names it).
  return SshFailure.authenticationFailed;
}

/// The errno of a socket error on this platform.
int _errno({required int linux, required int macos, required int windows}) =>
    Platform.isWindows
        ? windows
        : (Platform.isMacOS || Platform.isIOS ? macos : linux);

SshFailure _classifySocketException(SocketException error) {
  final code = error.osError?.errorCode;
  if (code != null) {
    if (code == _errno(linux: 111, macos: 61, windows: 10061)) {
      return SshFailure.connectionRefused; // ECONNREFUSED
    }
    if (code == _errno(linux: 110, macos: 60, windows: 10060)) {
      return SshFailure.timeout; // ETIMEDOUT
    }
    if (code == _errno(linux: 113, macos: 65, windows: 10065)) {
      return SshFailure.noRouteToHost; // EHOSTUNREACH
    }
    if (code == _errno(linux: 101, macos: 51, windows: 10051)) {
      return SshFailure.networkUnreachable; // ENETUNREACH
    }
  }
  // The connect timeout of dart:io has no OS error ("Connection timed out,
  // host: ..."). A socket error is never a failed login.
  return _classifyText(error.toString(), mayBeLogin: false);
}

/// The text search that nix-infra always used, now the last fallback.
SshFailure _classifyText(String text, {bool mayBeLogin = true}) {
  if (text.contains('Connection refused')) return SshFailure.connectionRefused;
  if (text.contains('timed out') || text.contains('timeout')) {
    return SshFailure.timeout;
  }
  if (mayBeLogin &&
      (text.contains('Authentication failed') || text.contains('auth'))) {
    return SshFailure.authenticationFailed;
  }
  if (text.contains('No route to host')) return SshFailure.noRouteToHost;
  if (text.contains('Network is unreachable')) {
    return SshFailure.networkUnreachable;
  }
  return SshFailure.other;
}

/// The text of [error] in an "other" message. For a login that dartssh2
/// ended because the handshake failed, the error of the handshake: the text
/// of the `SSHAuthAbortError` does not name its reason.
String _sshErrorText(Object error) {
  if (error is SSHAuthAbortError) {
    final handshakeFailure = _handshakeFailure(error);
    if (handshakeFailure != null) return handshakeFailure.toString();
  }
  return error.toString();
}

const _connectionRefusedReason = 'Reason: Connection refused - SSH service '
    'may not be running or firewall is blocking port 22';
const _connectionTimeoutReason =
    'Reason: Connection timeout - server may be unreachable or offline';

String _failedToConnect(ClusterNode node) =>
    'Failed to connect to server "${node.name}" at ${node.ipAddr}:22\n';

/// The text of a failed [runCommandOverSsh] on [node]. An error about the
/// key of [node] gives its text of design §7 ([sshKeyErrorMessage]).
String sshCommandErrorMessage(ClusterNode node, Object error) =>
    sshKeyErrorMessage(node, error) ??
    switch (classifySshError(error)) {
      SshFailure.connectionRefused =>
        '${_failedToConnect(node)}$_connectionRefusedReason'
            '${vpnRequiredHint(node)}',
      SshFailure.timeout => '${_failedToConnect(node)}$_connectionTimeoutReason'
          '${vpnRequiredHint(node)}',
      SshFailure.authenticationFailed => sshAuthenticationFailedMessage(node),
      SshFailure.noRouteToHost ||
      SshFailure.networkUnreachable ||
      SshFailure.other =>
        'Failed to execute command on server "${node.name}" at '
            '${node.ipAddr}:22\n'
            'Reason: ${_sshErrorText(error)}${vpnRequiredHint(node)}',
    };

/// The text of a failed [openShellOverSsh] to [node]. An error about the
/// key of [node] gives its text of design §7 ([sshKeyErrorMessage]).
String sshShellErrorMessage(ClusterNode node, Object error) =>
    sshKeyErrorMessage(node, error) ??
    switch (classifySshError(error)) {
      SshFailure.connectionRefused =>
        '${_failedToConnect(node)}$_connectionRefusedReason',
      SshFailure.timeout => '${_failedToConnect(node)}$_connectionTimeoutReason',
      SshFailure.authenticationFailed => sshAuthenticationFailedMessage(node),
      SshFailure.noRouteToHost ||
      SshFailure.networkUnreachable ||
      SshFailure.other =>
        'Failed to open SSH shell to server "${node.name}" at '
            '${node.ipAddr}:22\n'
            'Reason: ${_sshErrorText(error)}',
    };

/// The text of a failed [waitAndGetSshConnection] to [node]; [error] is the
/// error of the last try, if any.
String sshConnectErrorMessage(ClusterNode node, Object? error) {
  final reason = error == null
      ? 'Reason: Unknown error'
      : switch (classifySshError(error)) {
          SshFailure.connectionRefused => _connectionRefusedReason,
          SshFailure.timeout => _connectionTimeoutReason,
          SshFailure.noRouteToHost => 'Reason: No route to host - check '
              'network configuration and IP address',
          SshFailure.networkUnreachable =>
            'Reason: Network unreachable - check your network connection',
          SshFailure.authenticationFailed || SshFailure.other =>
            // An error that is not an Exception was shown wrapped in one.
            'Reason: ${error is Exception ? error : Exception(error)}',
        };
  return '${_failedToConnect(node)}$reason${vpnRequiredHint(node)}';
}

/// The output and the exit status of a command that ran on a machine.
class SshCommandResult {
  const SshCommandResult(this.output, this.exitStatus);

  /// What the command wrote to stdout and stderr, in the order it arrived.
  final String output;

  /// The exit status of the command. Null when the command was killed by a
  /// signal, or the server sent no status; that counts as a failure.
  final int? exitStatus;

  /// Whether the command exited with status 0.
  bool get succeeded => exitStatus == 0;

  /// The exit status for a message: `exit 3`, or `no exit status`.
  String get exitText =>
      exitStatus == null ? 'no exit status' : 'exit $exitStatus';
}

/// Runs [cmd] on the open connection [sshClient] and returns its output and
/// exit status. A command that fails does not throw; an SSH error does.
Future<SshCommandResult> runWithStatus(SSHClient sshClient, String cmd) async {
  final res = await sshClient.runWithResult(cmd);
  return SshCommandResult(utf8.decode(res.output), res.exitCode);
}

/// Runs [cmd] on the open connection [sshClient] to the machine [nodeName],
/// and throws an [Exception] that names [step], the machine, the exit status
/// and the output when the command fails.
Future<void> runOrThrow(SSHClient sshClient, String cmd,
    {required String nodeName, required String step}) async {
  final result = await runWithStatus(sshClient, cmd);
  if (result.succeeded) return;
  final output = result.output.trim();
  throw Exception('$step failed on $nodeName (${result.exitText})'
      '${output.isEmpty ? '' : ':\n$output'}');
}

/// Runs [run] for each of [nodes] in parallel and prints the output of each
/// node ([echoFromNode]) when it is there.
///
/// Returns the nodes where the command failed, in the order of [nodes], each
/// as `<name> (exit <n>)`; empty when it succeeded on every node.
///
/// Every node is waited for, so a failure does not cut off the output of the
/// others. When [run] throws for a node (such as a node that cannot be
/// reached), the first such error is rethrown at the end, after a line that
/// names the nodes where the command failed.
Future<List<String>> runOnNodes(Iterable<ClusterNode> nodes,
    Future<SshCommandResult> Function(ClusterNode node) run) async {
  final targets = nodes.toList();
  final failures = List<String?>.filled(targets.length, null);
  (Object, StackTrace)? firstError;

  await Future.wait([
    for (final (index, node) in targets.indexed)
      () async {
        try {
          final result = await run(node);
          echoFromNode(node.name, result.output);
          if (!result.succeeded) {
            failures[index] = '${node.name} (${result.exitText})';
          }
        } catch (error, stackTrace) {
          firstError ??= (error, stackTrace);
        }
      }(),
  ]);

  final failed = failures.nonNulls.toList();
  if (firstError case (final error, final stackTrace)) {
    if (failed.isNotEmpty) {
      echo('ERROR! Command failed on: ${failed.join(', ')}');
    }
    Error.throwWithStackTrace(error, stackTrace);
  }
  return failed;
}

/// How long after the end of the run time the machine kills a command that
/// ignored the first signal (`timeout -k`).
const _killAfter = Duration(seconds: 5);

/// How long nix-infra waits for the machine to end a command before it gives
/// up: [_killAfter] and time for the answer.
const _localGrace = Duration(seconds: 10);

/// Runs [cmd] like [runWithStatus], but not longer than [runTimeout], and
/// reads at most [maxOutputBytes] of its output (stdout and stderr together).
///
/// The machine ends the command itself (`timeout`), so nothing is left there
/// when the connection breaks. When a limit was reached, the output so far is
/// returned with a last line that says so, and the caller must close
/// [sshClient]. The command gets no input. Output that is not UTF-8 is shown
/// with replacement characters.
Future<SshCommandResult> _runWithLimits(SSHClient sshClient, String cmd,
    {required Duration? runTimeout, required int? maxOutputBytes}) async {
  // `timeout` takes whole seconds here, at least one.
  final seconds = runTimeout == null
      ? null
      : max(1, (runTimeout.inMilliseconds / 1000).ceil());
  // `timeout` puts itself and the command in a process group of their own,
  // and signals the whole group. `exec`: the signal below reaches `timeout`.
  final limited = seconds == null
      ? cmd
      : 'exec timeout -k ${_killAfter.inSeconds} $seconds '
          'sh -c ${shellQuoteScript(cmd)} </dev/null';

  // The login has its own time limit.
  await sshClient.authenticated;

  final output = BytesBuilder(copy: false);
  final stopped = Completer<String>(); // the reason, for the last line
  void stop(String reason) {
    if (!stopped.isCompleted) stopped.complete(reason);
  }

  void add(Uint8List data) {
    if (stopped.isCompleted) return;
    final room = maxOutputBytes == null
        ? data.length
        : maxOutputBytes - output.length;
    if (data.length <= room) {
      output.add(data);
    } else {
      output.add(Uint8List.sublistView(data, 0, room));
      stop('output cut at $maxOutputBytes bytes');
    }
  }

  final clock = Stopwatch()..start();
  final timer = seconds == null
      ? null
      : Timer(Duration(seconds: seconds) + _localGrace,
          () => stop('stopped after $seconds s'));

  SSHSession? session;
  Future<int?> run() async {
    final started = session = await sshClient.execute(limited);
    await Future.wait(
        [started.stdout.forEach(add), started.stderr.forEach(add)]);
    await started.done;
    return started.exitCode;
  }

  int? exitStatus;
  try {
    // An error of the command after a stop is not looked at.
    await Future.any([
      run().then((status) => exitStatus = status),
      stopped.future,
    ]);
  } finally {
    timer?.cancel();
  }

  if (stopped.isCompleted) {
    exitStatus = null;
    try {
      session?.kill(SSHSignal.TERM);
    } on SSHError {
      // The channel is closed: the command ended by itself just as the limit
      // was reached. dartssh2 then throws "Channel closed before receiving
      // request reply". The output so far is the result.
    }
  } else if (seconds != null &&
      (exitStatus == 124 ||
          // Killed, because it ignored the first signal.
          (exitStatus == null || exitStatus == 137) &&
              clock.elapsed.inSeconds >= seconds)) {
    stop('stopped after $seconds s');
  }

  final text = utf8.decode(output.takeBytes(), allowMalformed: true);
  if (!stopped.isCompleted) return SshCommandResult(text, exitStatus);
  final lineBreak = text.isEmpty || text.endsWith('\n') ? '' : '\n';
  return SshCommandResult(
      '$text$lineBreak[nix-infra: ${await stopped.future}]\n', exitStatus);
}

/// Runs [cmd] on [node] over SSH and returns its output.
///
/// The exit status is not reported: a command that fails returns its output
/// like one that succeeds. Use [runCommandOverSshWithStatus] when a failure
/// matters. (There, a null exit status means that the command was killed by
/// a signal or the server sent no status, which counts as a failure.)
///
/// Identities, errors, the limits, [connectTimeout] and [port] are as in
/// [runCommandOverSshWithStatus].
Future<String> runCommandOverSsh(
        Directory workingDir, ClusterNode node, String cmd,
        {Duration? connectTimeout,
        Duration? runTimeout,
        int? maxOutputBytes,
        int port = 22}) async =>
    (await runCommandOverSshWithStatus(workingDir, node, cmd,
            connectTimeout: connectTimeout,
            runTimeout: runTimeout,
            maxOutputBytes: maxOutputBytes,
            port: port))
        .output;

/// The form of [runCommandOverSsh]: runs a command on a node and returns its
/// output. A test passes a function that records what would be sent.
typedef RemoteCommandRunner = Future<String> Function(
    Directory workingDir, ClusterNode node, String cmd,
    {Duration? connectTimeout, Duration? runTimeout, int? maxOutputBytes});

/// Runs [cmd] on [node] over SSH and returns its output and exit status.
///
/// A command that fails does not throw: check [SshCommandResult.succeeded].
/// A null [SshCommandResult.exitStatus] means that the command was killed by
/// a signal, or that the server sent no status; it counts as a failure.
///
/// The identities of [node] are resolved first ([identitiesOf]): a machine
/// whose key is not available is not contacted, and in [HostKeyMode.strict]
/// neither is one without a recorded host key. A host key that is refused is
/// thrown as a [HostKeyException], before the login; every other error as an
/// [Exception] with the text of [sshCommandErrorMessage].
///
/// [connectTimeout], when given, bounds the TCP connect, the SSH handshake
/// and the login, each of them (the MCP tools pass `--ssh-timeout`), and
/// each request to the ssh-agent. [port] is a seam for the tests against a
/// local `sshd`; nix-infra always uses 22.
///
/// [runTimeout] bounds how long the command runs, in whole seconds, and
/// [maxOutputBytes] how much of its output is read. The MCP tools pass both;
/// without them there is no limit. A command that reached a limit does not
/// throw: the last line of its output says so (`[nix-infra: stopped after
/// 60 s]`, `[nix-infra: output cut at 1048576 bytes]`), and it counts as a
/// failure. With [runTimeout] the command gets no input and is run by `sh`.
Future<SshCommandResult> runCommandOverSshWithStatus(
    Directory workingDir, ClusterNode node, String cmd,
    {Duration? connectTimeout,
    Duration? runTimeout,
    int? maxOutputBytes,
    int port = 22}) async {
  SSHSocket? socket;
  SSHClient? sshClient;

  try {
    requireRecordedHost(workingDir, node, port: port);
    final identities =
        await identitiesOf(workingDir, node, agentTimeout: connectTimeout);

    socket =
        await SSHSocket.connect(node.ipAddr, port, timeout: connectTimeout);

    sshClient = _newSshClient(workingDir, node, socket,
        identities: identities, timeout: connectTimeout, port: port);

    if (runTimeout == null && maxOutputBytes == null) {
      final res = await runWithStatus(sshClient, cmd);
      await closeSshQuietly(sshClient);
      return res;
    }

    final res = await _runWithLimits(sshClient, cmd,
        runTimeout: runTimeout, maxOutputBytes: maxOutputBytes);
    // Not longer than this: the machine may not answer any more.
    await closeSshQuietly(sshClient)
        .timeout(_killAfter, onTimeout: socket.destroy);
    return res;
  } catch (e) {
    socket?.destroy();
    await closeSshQuietly(sshClient);
    if (hostKeyErrorOf(e) case final hostKeyError?) throw hostKeyError;
    throw Exception(sshCommandErrorMessage(node, e));
  }
}

Future<void> portForward(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
  ClusterNode target,
  int localPort,
  int remotePort, {
  bool overlayNetwork = true,
}) async {
  String? overlayIp;
  if (overlayNetwork) {
    final overlayMeshIps = await getOverlayMeshIps(workingDir, cluster);
    overlayIp = overlayMeshIps[target.name];
  }

  if (overlayIp == null) {
    throw Exception('Target node ${target.name} has no mesh-ip');
  }

  final SSHSocket connection = await waitAndGetSshConnection(target);
  final SSHClient sshClient =
      await getSshClient(workingDir, target, connection);

  final ServerSocket serverSocket;
  try {
    serverSocket = await ServerSocket.bind('127.0.0.1', localPort);
  } catch (_) {
    await closeSshQuietly(sshClient);
    rethrow;
  }

  // Ctrl-C (or SIGTERM) stops the command: close the local server socket, so
  // that the forward ends and its SSH client is closed.
  final signalSubscriptions = [
    ProcessSignal.sigint.watch().listen((_) => serverSocket.close()),
    if (!Platform.isWindows)
      ProcessSignal.sigterm.watch().listen((_) => serverSocket.close()),
  ];
  try {
    await forwardLocalPort(sshClient, serverSocket, overlayIp, remotePort);
  } finally {
    for (final subscription in signalSubscriptions) {
      await subscription.cancel();
    }
  }
}

/// Forwards each connection to [serverSocket] through [sshClient] to
/// [remoteHost]:[remotePort] until the forward ends: [serverSocket] is closed,
/// the SSH connection ends, or a channel cannot be opened (that error is
/// rethrown, as before).
///
/// When the forward ends, the open connections are ended, and [serverSocket]
/// and [sshClient] are closed.
Future<void> forwardLocalPort(SSHClient sshClient, ServerSocket serverSocket,
    String remoteHost, int remotePort) async {
  final connections = <Socket>{};

  // The SSH connection ends (the machine closes it, or the network fails):
  // stop accepting connections.
  unawaited(sshClient.done
      .then((_) {}, onError: (_) {})
      .whenComplete(() => serverSocket.close()));

  try {
    await for (final socket in serverSocket) {
      final SSHForwardChannel forward;
      try {
        forward = await sshClient.forwardLocal(remoteHost, remotePort);
      } catch (_) {
        socket.destroy();
        rethrow;
      }
      connections.add(socket);
      unawaited(socket.done
          .then((_) {}, onError: (_) {})
          .whenComplete(() => connections.remove(socket)));
      forward.stream.cast<List<int>>().pipe(socket);
      socket.cast<List<int>>().pipe(forward.sink);
    }
  } finally {
    await serverSocket.close();
    for (final socket in connections.toList()) {
      socket.destroy();
    }
    await closeSshQuietly(sshClient);
  }
}

/// Uploads `app_modules/<appModule>/action.sh` to [target], runs it with the
/// arguments [cmd] and the variables [envVars] (each `<name>=<value>`), and
/// returns its output and exit status.
///
/// [cmd] is split into words as a shell does it, but nothing in it is
/// expanded ([splitShellWords]). Placeholders in the values of [envVars] are
/// replaced. The script and the variables are sent as files in a new folder
/// that only the user of the connection can open.
///
/// An action that fails does not throw: check [SshCommandResult.succeeded].
/// The folder is removed from [target] afterwards, also when it fails.
/// Throws before any node is contacted when [appModule], [cmd] or [envVars]
/// cannot be used.
///
/// [port] and [remoteParentDir] are seams for the tests against a local
/// `sshd`; nix-infra always uses the defaults.
Future<SshCommandResult> runActionScriptOverSsh(
  Directory workingDir,
  Iterable<ClusterNode> cluster, {
  required ClusterNode target,
  required String appModule,
  required String cmd,
  required Iterable<String> envVars,
  bool debug = false,
  bool overlayNetwork = true,
  int port = 22,
  String remoteParentDir = '/root',
}) async {
  checkPathSegment(appModule, 'app module');
  final variables = parseActionVariables(envVars);
  final remoteDir = '$remoteParentDir/.nix-infra-action-${randomHex(8)}';
  final actionCommand = runActionCommand(remoteDir, splitShellWords(cmd));

  // Create list of variable substitutions
  final substitutions = Map.fromEntries(
      cluster.map((node) => MapEntry('${node.name}.ipv4', node.ipAddr)));

  if (overlayNetwork) {
    final overlayMeshIps = await getOverlayMeshIps(workingDir, cluster);
    for (final entry in overlayMeshIps.entries) {
      substitutions['${entry.key}.overlayIp'] = entry.value;
    }
  }

  Map<String, String> nodeSubstitutions = Map.from(substitutions);
  nodeSubstitutions['localhost.hostname'] = target.name;
  nodeSubstitutions['localhost.ipv4'] = target.ipAddr;
  nodeSubstitutions['localhost.overlayIp'] =
      substitutions['${target.name}.overlayIp'] ??
          '-- overlayIp not found in etcd --';

  final script = File('${workingDir.path}/app_modules/$appModule/action.sh');
  final envFile = actionEnvFile([
    for (final (:name, :value) in variables)
      (name: name, value: substitute(value, nodeSubstitutions)),
  ]);

  // Never print the values of the variables, [cmd] or the command line that
  // is built from it, also not with [debug]: users pass secrets in both,
  // and the output ends up in terminals and CI logs.
  if (debug) {
    echoDebug(jsonEncode(nodeSubstitutions));
    echoDebug('Script: app_modules/$appModule/action.sh');
    echoDebug('Variables: ${variables.map((v) => v.name).join(', ')}');
  }

  final SSHSocket connection =
      await waitAndGetSshConnection(target, port: port);
  final SSHClient sshClient =
      await getSshClient(workingDir, target, connection, port: port);
  SftpClient? sftp;
  try {
    // The files exist with their mode before anything is written to them.
    await runOrThrow(sshClient, createActionFolderCommand(remoteDir),
        nodeName: target.name, step: 'Creating the folder for the action');
    sftp = await sshClient.sftp();
    await sftpWrite(sftp, envFile, '$remoteDir/env');
    await sftpSend(sftp, script.path, '$remoteDir/action.sh');

    return await runWithStatus(sshClient, actionCommand);
  } finally {
    // Cleanup, also when the action failed or an error is thrown. An error
    // of the cleanup must not hide the result or that error.
    try {
      await sshClient.run(removeActionFolderCommand(remoteDir));
    } catch (_) {
      // Ignored, see above.
    }
    await closeSshQuietly(sshClient, sftp: sftp);
  }
}

Future<void> waitForSsh(Iterable<ClusterNode> nodes) async {
  stdout.write('- ssh: ');
  final sshSessions = nodes.map((node) async {
    // Only waits until the SSH port answers; no login, so no key.
    var maxTries = 20;
    while (maxTries-- > 0) {
      try {
        final socket = await SSHSocket.connect(
          node.ipAddr,
          22,
          timeout: sshTimeoutDuration,
        );
        socket.destroy();
        stdout.write('!'); // SSH is up
        return;
      } catch (e) {
        stdout.write('.');
        await Future.delayed(const Duration(milliseconds: 500));
      }
    }
  });
  await Future.wait(sshSessions);
  print(''); // Add a newline
}

/// A TCP connection to the SSH port of [node], tried again until it answers.
///
/// [port] is a seam for the tests against a local `sshd`; nix-infra always
/// uses 22.
Future<SSHSocket> waitAndGetSshConnection(ClusterNode node,
    {int maxTries = 20, Duration? totalBudget, int port = 22}) async {
  Object? lastError;

  if (totalBudget != null) {
    // Each attempt takes up to ~1.5s (1s connect timeout + 500ms delay).
    final tries = (totalBudget.inMilliseconds / 1500).floor();
    maxTries = tries > 0 ? tries : 1;
  }

  while (maxTries-- > 0) {
    try {
      final socket = await SSHSocket.connect(
        node.ipAddr,
        port,
        timeout: sshTimeoutDuration,
      );
      print(''); // Add a newline
      return socket;
    } catch (e) {
      lastError = e;
      stdout.write(':');
      await Future.delayed(const Duration(milliseconds: 500));
    }
  }

  throw Exception(sshConnectErrorMessage(node, lastError));
}

/// The only place that creates an [SSHClient], so that no connection is made
/// without a check of the host key ([checkHostKey]).
///
/// The client logs in after the check. When the check fails, `authenticated`
/// and the first use of the client throw an error that [hostKeyErrorOf]
/// reads. [onHostKey] replaces the check: the client goes on when it returns
/// true.
SSHClient _newSshClient(
  Directory workingDir,
  ClusterNode node,
  SSHSocket socket, {
  required List<SSHIdentity> identities,
  String? username,
  Duration? timeout,
  int port = 22,
  bool Function(Uint8List hostKey)? onHostKey,
}) =>
    SSHClient(
      socket,
      username: username ?? node.username,
      identities: identities,
      algorithms: SSHAlgorithms(
          hostkey: hostKeyAlgorithmsFor(workingDir, node, port: port)),
      onVerifyHostKeyBlob: (type, fingerprint, hostKey) async {
        if (onHostKey != null) return onHostKey(hostKey);
        await checkHostKey(workingDir, node, hostKey, port: port);
        return true;
      },
      handshakeTimeout: timeout,
      authTimeout: timeout,
    );

/// The host key (its blob) that [node] offers now, without a check and
/// without a login.
///
/// [timeout] bounds the TCP connect and the SSH handshake, each of them.
/// [port] is a seam for the tests; nix-infra always uses 22. Throws an
/// [Exception] with the text of [sshCommandErrorMessage] when the machine
/// cannot be reached.
Future<Uint8List> fetchHostKey(Directory workingDir, ClusterNode node,
    {Duration timeout = const Duration(seconds: 10), int port = 22}) async {
  SSHSocket? socket;
  SSHClient? sshClient;
  Uint8List? offered;
  try {
    socket = await SSHSocket.connect(node.ipAddr, port, timeout: timeout);
    sshClient = _newSshClient(workingDir, node, socket,
        identities: const [], timeout: timeout, port: port, onHostKey: (key) {
      offered = key;
      return false; // Ends the connection.
    });
    await sshClient.authenticated;
  } catch (e) {
    if (offered == null) {
      if (hostKeyErrorOf(e) case final hostKeyError?) throw hostKeyError;
      throw Exception(sshCommandErrorMessage(node, e));
    }
  } finally {
    await closeSshQuietly(sshClient);
    socket?.destroy();
  }
  return offered!;
}

/// An SSH client on [connection] that is logged in to [node] with its key
/// ([identitiesOf]: the key file, or the key of the ssh-agent that the key
/// map gives [node]).
///
/// The host key of [node] is checked before the login ([checkHostKey]): when
/// it is refused, [connection] is closed and a [HostKeyException] is thrown.
/// Another error of the login is thrown at the first use of the client.
///
/// [identities], when given, are used as they are: a caller that resolved
/// them before it connected (so a machine whose key is not available is not
/// contacted) passes them. When the identities cannot be resolved here,
/// [connection] is closed and the [NodeKeyException] is thrown.
///
/// [timeout], when given, bounds the SSH handshake and the login, each of
/// them (dartssh2 `handshakeTimeout` and `authTimeout`), and each request to
/// the ssh-agent. The MCP tools pass `--ssh-timeout`; the CLI passes nothing
/// and waits as it always did.
///
/// [username] replaces the one of [node]. [port] is the port of [connection],
/// a seam for the tests against a local `sshd`; nix-infra always uses 22.
Future<SSHClient> getSshClient(
    Directory workingDir, ClusterNode node, connection,
    {Duration? timeout,
    List<SSHIdentity>? identities,
    String? username,
    int port = 22}) async {
  final SSHClient sshClient;
  try {
    sshClient = _newSshClient(workingDir, node, connection as SSHSocket,
        identities: identities ??
            await identitiesOf(workingDir, node, agentTimeout: timeout),
        username: username,
        timeout: timeout,
        port: port);
  } catch (_) {
    if (connection is SSHSocket) connection.destroy();
    rethrow;
  }
  try {
    await sshClient.authenticated;
  } catch (e) {
    if (hostKeyErrorOf(e) case final hostKeyError?) {
      await closeSshQuietly(sshClient);
      throw hostKeyError;
    }
  }
  return sshClient;
}

Future<SSHSession> getSshShell(
  SSHClient sshClient, {
  listenToStdOut = false,
  listenToStdErr = false,
}) async {
  final shell = await sshClient.shell();
  if (listenToStdOut) {
    stdout.addStream(shell.stdout);
  }
  if (listenToStdErr) {
    stderr.addStream(shell.stderr);
  }
  return shell;
}

Future<void> openShellOverSsh(Directory workingDir, ClusterNode node) async {
  SSHSocket? socket;
  SSHClient? sshClient;
  SSHSession? shell;

  try {
    final identities = await identitiesOf(workingDir, node);

    socket = await SSHSocket.connect(node.ipAddr, 22);

    sshClient = _newSshClient(workingDir, node, socket, identities: identities);

    shell = await sshClient.shell(
        pty: SSHPtyConfig(
            height: stdout.terminalLines,
            width: stdout.terminalColumns,
            type: 'xterm-256color'));
    stdout.addStream(shell.stdout);
    stderr.addStream(shell.stderr);

    stdin.echoMode = false;
    stdin.lineMode = false;

    stdin.listen((List<int> data) {
      final uint8Data = Uint8List.fromList(data);
      shell!.write(uint8Data);
    });

    await shell.done;

    stdin.echoMode = true;
    stdin.lineMode = true;

    shell.close();
    await closeSshQuietly(sshClient);
  } catch (e) {
    // Restore terminal settings on error
    stdin.echoMode = true;
    stdin.lineMode = true;

    shell?.close();
    await closeSshQuietly(sshClient);
    socket?.destroy();

    if (hostKeyErrorOf(e) case final hostKeyError?) throw hostKeyError;
    throw Exception(sshShellErrorMessage(node, e));
  }
}

/// Makes the Ed25519 key pair `ssh/<sshKeyName>` and `ssh/<sshKeyName>.pub`
/// in [workingDir], with the comment [email], unless the private key exists.
///
/// The private key has no passphrase, because nix-infra cannot use a key with
/// one: a text about this is printed. No file is overwritten: an
/// `<sshKeyName>.pub` without its private key throws an [Exception].
///
/// [batch] has no effect: `ssh-keygen` asks nothing.
Future<void> createSshKeyPair(
    Directory workingDir, String email, String sshKeyName,
    {bool debug = false, bool batch = false}) async {
  // It becomes the name of a file in `ssh/`.
  checkPathSegment(sshKeyName, 'SSH key name');
  checkNoControlChars(email, 'SSH e-mail');

  final sshKeysDir = Directory('${workingDir.path}/ssh');
  if (!sshKeysDir.existsSync()) {
    echo('Create ssh dir');
    mkdir(sshKeysDir.path);
    await runLocal('chmod', ['700', sshKeysDir.path], debug: debug);
  }

  final sshKeyFile = File('${sshKeysDir.path}/$sshKeyName');
  if (!sshKeyFile.existsSync()) {
    if (File('${sshKeyFile.path}.pub').existsSync()) {
      // ssh-keygen would replace it without a question.
      throw Exception('ssh/$sshKeyName.pub exists without its private key '
          'ssh/$sshKeyName. Move it away, or choose another key name.');
    }
    echo('Creating SSH key $sshKeyName...');
    await runLocal(
        'ssh-keygen',
        [
          '-t', 'ed25519', //
          '-N', '',
          '-C', email,
          '-f', sshKeyFile.path,
          if (!debug) '-q',
        ],
        debug: debug);
    echo('The private key file ssh/$sshKeyName is not encrypted: whoever can '
        'read it can log in to the machines.\n'
        'To keep the key out of a file, use an SSH agent and a key map '
        '(SSH_KEY_MAP_PATH).');
    if (debug) echoDebug('Created $sshKeyName ($email)');
  } else {
    echo('SSH key $sshKeyName exists');
  }
}
