import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart' show SSHIdentity, SSHKeyPair;
import 'package:path/path.dart' as p;

import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart' show getSshKeyAsPemFromNode;
import 'package:nix_infra/key_file_mode.dart';
import 'package:nix_infra/known_hosts.dart';
import 'package:nix_infra/ssh_agent.dart';
import 'package:nix_infra/ssh_key_errors.dart';
import 'package:nix_infra/ssh_key_path.dart' show publicKeyOfKeyFile;
import 'package:nix_infra/types.dart';

// One place for "the key of a machine" (docs/design/ssh_agent_keys.md
// §6.2). These three functions are the only code that reads a key for a
// login ([identitiesOf]), reads the public key of a machine ([publicKeyOf])
// or builds an `ssh` command line for a machine ([sshCommand], which
// [withSshCommand] and [runSsh] use). Each one follows the key source of the
// machine ([ClusterNode.keySource]):
//
// - [KeyFileSource]: the private key file, as before.
// - [AgentKeySource]: the key of the ssh-agent with the fingerprint of the
//   machine, and only that key. The agent is asked at each call; nothing
//   of the agent is kept.
// - [UnavailableKeySource], [KeyMapUnreadableSource]: a [NodeKeyException];
//   no other key is tried.
//
// Every error about the key is a [NodeKeyException], whose text holds no
// path (design §7).

/// The identities that log in to [node].
///
/// - Key file: the key pairs of the private key file
///   ([ClusterNode.getEffectiveSshKeyPath]), as before. A file that is
///   missing, cannot be read, has a passphrase or is not a private key
///   gives a [NodeKeyFileException] (its text names no path and no byte of
///   the key).
/// - Agent key: one identity, the key of the agent with the fingerprint of
///   the machine (`agentIdentityFor` of lib/ssh_agent.dart). The agent is
///   asked now; call this function for each login.
/// - Not available: a [NodeKeyException].
///
/// [agentSocket], when given, is used in place of the socket of the key
/// source; [agentTimeout] bounds each request to the agent.
Future<List<SSHIdentity>> identitiesOf(Directory workingDir, ClusterNode node,
    {String? agentSocket, Duration? agentTimeout}) async {
  final source = node.keySource;
  if (source is KeyFileSource) return _keyFileIdentities(workingDir, node);
  final (fingerprint, socket) = _agentKeyOf(node, agentSocket);
  try {
    return [
      await agentIdentityFor(socket, fingerprint,
          timeout: agentTimeout ?? sshAgentDefaultTimeout)
    ];
  } on SshAgentException catch (e) {
    throw nodeKeyErrorOfAgent(node, e);
  }
}

/// The public key of [node], the one written as root's authorized key
/// (`[%%sshKey%%]` of configuration.nix): `<type> <base64>`.
///
/// - Key file: `<private key file>.pub` when it exists, else the line
///   derived from the private key (`publicKeyOfKeyFile` of
///   lib/ssh_key_path.dart). For a project with `ssh/<name>` and
///   `ssh/<name>.pub` the result is the content of `ssh/<name>.pub`, as
///   before. Its errors name the path: only the CLI uses it.
/// - Agent key: the public key that the agent lists for the fingerprint of
///   the machine, without a comment.
/// - Not available: a [NodeKeyException].
Future<String> publicKeyOf(Directory workingDir, ClusterNode node,
    {String? agentSocket, Duration? agentTimeout}) async {
  if (node.keySource is KeyFileSource) {
    return publicKeyOfKeyFile(node.getEffectiveSshKeyPath(workingDir.path));
  }
  final (fingerprint, socket) = _agentKeyOf(node, agentSocket);
  try {
    final client = SshAgentClient(socket,
        timeout: agentTimeout ?? sshAgentDefaultTimeout);
    return (await client.findIdentity(fingerprint)).publicKeyLine;
  } on SshAgentException catch (e) {
    throw nodeKeyErrorOfAgent(node, e);
  }
}

/// An `ssh` command line for a machine ([sshCommand]), as a program and its
/// arguments: no shell reads it. [dispose] it when the command has run.
final class SshCommand {
  SshCommand._(
      List<String> arguments, this._tempDir, this._workingDir, this._node,
      {required bool isRecorded})
      : arguments = List.unmodifiable(arguments),
        _isRecorded = isRecorded;

  /// The program: `ssh`, looked up on PATH.
  String get program => 'ssh';

  /// The options and `root@<ip>`, without a remote command. The caller adds
  /// the remote command as one more argument; [run] does.
  final List<String> arguments;

  /// The folder of the temporary public key file, for an agent key.
  final Directory? _tempDir;

  final Directory _workingDir;
  final ClusterNode _node;

  /// Whether a host key of the machine is recorded.
  bool _isRecorded;

  /// The temporary public key file that [arguments] names with `-i`, for an
  /// agent key; null for a key file.
  String? get publicKeyFile =>
      _tempDir == null ? null : p.join(_tempDir.path, _publicKeyFileName);

  /// Runs [remoteCommand] on the machine and returns the exit status of
  /// `ssh`: the one of the command, or 255 when `ssh` itself failed. A
  /// status other than 0 does not throw.
  ///
  /// The shell of the machine reads [remoteCommand]: quote every value in it
  /// with `shellQuote` (lib/escape.dart).
  ///
  /// The command reads [stdin], or nothing when it is null. [onStdout] and
  /// [onStderr] get the output in pieces, as it arrives; without them it is
  /// dropped. Throws the error of [stdin] when it cannot be read, and a
  /// [ProcessException] when `ssh` cannot be started.
  ///
  /// Throws a [HostKeyMismatchException] when the machine offers another host
  /// key than the recorded one; [onStderr] then does not get the warning of
  /// `ssh`. When `ssh` records the key of the machine, its fingerprint is
  /// printed.
  Future<int> run(
    String remoteCommand, {
    Stream<List<int>>? stdin,
    void Function(String text)? onStdout,
    void Function(String text)? onStderr,
  }) async {
    if (remoteCommand.isEmpty || remoteCommand.startsWith('-')) {
      // ssh opens a shell, or reads an option.
      throw ArgumentError.value(remoteCommand, 'remoteCommand');
    }
    final Process process;
    try {
      process = await Process.start(program, [...arguments, remoteCommand]);
    } on ProcessException catch (e) {
      // Without the arguments: they name the key file.
      throw ProcessException(program, const [], e.message, e.errorCode);
    }

    const decoder = Utf8Decoder(allowMalformed: true);
    final errors = _SshErrorOutput(onStderr ?? (_) {});
    final output = [
      process.stdout.transform(decoder).forEach(onStdout ?? (_) {}),
      process.stderr.transform(decoder).forEach(errors.add),
    ];

    (Object, StackTrace)? inputError;
    // An error of a write is handled below.
    process.stdin.done.ignore();
    try {
      if (stdin != null) {
        await process.stdin.addStream(stdin.transform(
            StreamTransformer.fromHandlers(handleError: (e, s, sink) {
          // Do not let the command take a part of the input for all of it.
          inputError ??= (e, s);
          process.kill();
          sink.close();
        })));
      }
      await process.stdin.close();
    } on IOException {
      // The command ended before it read all of its input: the exit status
      // tells why.
    }

    await Future.wait(output);
    final exitCode = await process.exitCode;
    if (exitCode == 255) {
      final offered = errors.refusedKey(knownHostsFile(_workingDir));
      if (offered != null) {
        throw HostKeyMismatchException(_node.name, _node.ipAddr,
            recorded: recordedHostKeys(_workingDir, _node), offered: offered);
      }
    }
    errors.flush();
    if (!_isRecorded) {
      final recorded = recordedHostKeys(_workingDir, _node);
      _isRecorded = recorded.isNotEmpty;
      for (final key in recorded) {
        reportRecordedHostKey(_node, key);
      }
    }
    if (inputError case (final error, final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return exitCode;
  }

  /// Deletes the temporary public key file, if there is one.
  Future<void> dispose() async {
    final dir = _tempDir;
    if (dir != null && await dir.exists()) await dir.delete(recursive: true);
  }
}

const _publicKeyFileName = 'key.pub';

/// The `ssh` command line for [node], up to `root@<ip>`.
///
/// `ssh -o IdentityAgent=<agent> -o IdentitiesOnly=yes -o IdentityFile=none -o ForwardAgent=no -i <key> <host key options> root@<ip>`
///
/// - Key file: the agent is `none`, and the key is the private key file.
/// - Agent key: the agent is the socket, and the key is the public key of the
///   machine in a temporary file (mode 600) in a new temporary folder.
///   [SshCommand.dispose] deletes the file; prefer [withSshCommand] or
///   [runSsh], which always do.
/// - Not available: a [NodeKeyException], and no file is written.
///
/// So `ssh` offers that one key, and never forwards an agent. The user's
/// `~/.ssh/config` stays in effect, because a machine behind a jump host needs
/// it: an `IdentityFile` there for the same host is offered as well.
///
/// The host key options make `ssh` use the `known_hosts` of the project, and
/// no other one, as the connections of dartssh2 do (lib/known_hosts.dart):
/// `StrictHostKeyChecking` is `accept-new` in [HostKeyMode.record] and `yes`
/// in [HostKeyMode.strict].
///
/// Throws a [HostKeyException] when the file `known_hosts` cannot be used, or
/// in [HostKeyMode.strict] when no host key is recorded. Throws an
/// [UnsafeValueException] for an address of [node] that is neither an IP
/// address nor a host name, and for a path that `ssh` would change: it has
/// its own expansion of `%` and `${`.
Future<SshCommand> sshCommand(Directory workingDir, ClusterNode node,
    {String? agentSocket}) async {
  final address = checkHost(
      node.ipAddr, 'the address of ${quoteForMessage(node.name)}');
  final knownHosts = _sshConfigPath(
      knownHostsFile(workingDir).path, 'the path of the project folder');
  // Also finds a line that cannot be read, which `ssh` would skip.
  final isRecorded = recordedHostKeys(workingDir, node).isNotEmpty;
  final strict = hostKeyMode == HostKeyMode.strict;
  if (strict && !isRecorded) throw HostKeyUnknownException(node.name, address);
  final target = [
    '-o', 'UserKnownHostsFile=$knownHosts', //
    '-o', 'GlobalKnownHostsFile=/dev/null',
    '-o', 'HashKnownHosts=no',
    '-o', 'UpdateHostKeys=no',
    '-o', 'StrictHostKeyChecking=${strict ? 'yes' : 'accept-new'}',
    'root@$address',
  ];
  // [identityFile] is the only key that nix-infra lets `ssh` offer: no other
  // key of an agent, and no default key of the user (`~/.ssh/id_*`).
  // `ssh` skips an `-i` file that does not exist, and would then try the
  // default keys; `IdentityFile=none` stops that, and adds no key itself.
  SshCommand command(String identityFile, Directory? tempDir,
          {required String identityAgent}) =>
      SshCommand._([
        '-o', 'IdentityAgent=$identityAgent', //
        '-o', 'IdentitiesOnly=yes',
        '-o', 'IdentityFile=none',
        '-o', 'ForwardAgent=no',
        '-i', _checkIdentityFile(identityFile),
        ...target,
      ], tempDir, workingDir, node, isRecorded: isRecorded);

  if (node.keySource is KeyFileSource) {
    final keyPath = node.getEffectiveSshKeyPath(workingDir.path);
    _warnAboutKeyFile(node, keyPath);
    return command(keyPath, null, identityAgent: 'none');
  }
  final (_, socket) = _agentKeyOf(node, agentSocket);
  final identityAgent = _sshConfigPath(socket, 'the socket of the SSH agent');
  final publicKey = await publicKeyOf(workingDir, node, agentSocket: socket);
  final dir = await Directory.systemTemp.createTemp('nix-infra-ssh-');
  try {
    final file = File(p.join(dir.path, _publicKeyFileName));
    await file.create(exclusive: true);
    await _chmod600(file.path);
    await file.writeAsString('$publicKey\n', flush: true);
    return command(file.path, dir, identityAgent: identityAgent);
  } catch (_) {
    await dir.delete(recursive: true);
    rethrow;
  }
}

/// Runs [run] with the `ssh` command line of [node] ([sshCommand]) and
/// deletes its temporary public key file afterwards, also when [run]
/// throws.
Future<T> withSshCommand<T>(Directory workingDir, ClusterNode node,
    Future<T> Function(SshCommand ssh) run,
    {String? agentSocket}) async {
  final ssh = await sshCommand(workingDir, node, agentSocket: agentSocket);
  try {
    return await run(ssh);
  } finally {
    await ssh.dispose();
  }
}

/// Runs [remoteCommand] on [node] with the program `ssh` and returns its
/// exit status. See [SshCommand.run] and [sshCommand].
Future<int> runSsh(
  Directory workingDir,
  ClusterNode node,
  String remoteCommand, {
  Stream<List<int>>? stdin,
  void Function(String text)? onStdout,
  void Function(String text)? onStderr,
}) =>
    withSshCommand(
        workingDir,
        node,
        (ssh) => ssh.run(remoteCommand,
            stdin: stdin, onStdout: onStdout, onStderr: onStderr));

/// Returns [path] when `ssh -i` takes it as it is.
///
/// `ssh` replaces `%h`, `${HOME}` and the like in it. `%%` does not help: `-i`
/// first looks for a file with the name as it was given.
String _checkIdentityFile(String path) {
  // The text holds no path, as the errors about a key do (design §7).
  if (path.contains('%') || path.contains(r'${')) {
    throw const UnsafeValueException('the path of the SSH key file',
        r'ssh cannot use a path that contains "%" or "${"');
  }
  return path;
}

/// [path] as the value of an `ssh -o <option>=` that takes a path. [what]
/// names the path in an error.
///
/// `ssh` reads the value as a line of its config file: words with quotes,
/// and `%` and `${` are expanded. An ordinary path is not changed.
String _sshConfigPath(String path, String what) {
  if (path.contains(r'${')) {
    // The text holds no path (design §7).
    throw UnsafeValueException(
        what, r'ssh cannot use a path that contains "${"');
  }
  final value = path.replaceAll('%', '%%');
  if (!value.contains(RegExp(r'''[\s"'\\#]'''))) return value;
  return '"${value.replaceAllMapped(RegExp(r'["\\]'), (m) => '\\${m[0]}')}"';
}

/// Passes on what `ssh` writes to stderr, but holds back its warning about a
/// host key, which is the first thing it writes: a frame of `@`.
class _SshErrorOutput {
  _SshErrorOutput(this._onText);

  static final _frame = '@' * 20;

  final void Function(String text) _onText;
  final _held = StringBuffer();
  bool _passOn = false;

  void add(String text) {
    if (_passOn) return _onText(text);
    _held.write(text);
    final held = '$_held';
    final canBeWarning = held.length < _frame.length
        ? _frame.startsWith(held)
        : held.startsWith(_frame);
    // The warning is shorter than this.
    if (!canBeWarning || held.length > 20000) flush();
  }

  /// Passes on what was held back.
  void flush() {
    _passOn = true;
    if (_held.isNotEmpty) _onText('$_held');
    _held.clear();
  }

  /// The key that the machine offered, when `ssh` refused it because another
  /// one is recorded in [knownHosts], else null.
  ///
  /// The path tells the warning from one of an `ssh` that ran on the machine.
  HostKeyInfo? refusedKey(File knownHosts) {
    final text = '$_held';
    if (!text.contains('REMOTE HOST IDENTIFICATION HAS CHANGED') ||
        !text.contains(knownHosts.path)) {
      return null;
    }
    final match = RegExp(r'fingerprint for the (\S+) key sent by the remote '
            r'host is\s+(SHA256:[A-Za-z0-9+/]+)')
        .firstMatch(text);
    if (match == null) return null;
    return (
      type: switch (match[1]!) {
        'ED25519' => 'ssh-ed25519',
        'RSA' => 'ssh-rsa',
        final other => other,
      },
      fingerprint: match[2]!,
    );
  }
}

/// The fingerprint and the agent socket of [node], which has an agent key;
/// [agentSocket] wins over the socket of the key source. Throws the
/// [NodeKeyException] of a machine whose key is not available, or of a
/// missing socket.
(String, String) _agentKeyOf(ClusterNode node, String? agentSocket) =>
    switch (node.keySource) {
      AgentKeySource(:final fingerprint, agentSocket: final sourceSocket) => (
          fingerprint,
          agentSocket ??
              sourceSocket ??
              (throw NodeKeyNoAgentSocketException(node.name))
        ),
      UnavailableKeySource(:final reason) =>
        throw NodeKeyUnavailableException(node.name, reason),
      KeyMapUnreadableSource(:final detail) =>
        throw NodeKeyMapUnreadableException(node.name, detail),
      KeyFileSource() => throw StateError('${node.name} uses a key file'),
    };

/// Warns once when other users can access the private key file [keyPath] of
/// [node]. `ssh` refuses such a file; dartssh2 does not look.
void _warnAboutKeyFile(ClusterNode node, String keyPath) =>
    warnIfOthersHaveAccess(
        keyPath, 'SSH key file of machine ${quoteForMessage(node.name)}');

/// The key pairs of the private key file of [node].
Future<List<SSHIdentity>> _keyFileIdentities(
    Directory workingDir, ClusterNode node) async {
  final keyPath = node.getEffectiveSshKeyPath(workingDir.path);
  final String pem;
  try {
    pem = await getSshKeyAsPemFromNode(workingDir, node);
  } on FileSystemException {
    // Its text holds the path: not passed on.
    throw NodeKeyFileException(
        node.name,
        keyPath,
        File(keyPath).existsSync()
            ? NodeKeyFileProblem.unreadable
            : NodeKeyFileProblem.missing);
  }
  _warnAboutKeyFile(node, keyPath);
  try {
    return [...SSHKeyPair.fromPem(pem)];
  } catch (_) {
    // The error of the parser can quote bytes of the key: not passed on.
    throw NodeKeyFileException(
        node.name,
        keyPath,
        _isEncryptedPem(pem)
            ? NodeKeyFileProblem.passphrase
            : NodeKeyFileProblem.invalid);
  }
}

bool _isEncryptedPem(String pem) {
  try {
    return SSHKeyPair.isEncryptedPem(pem);
  } catch (_) {
    return false;
  }
}

Future<void> _chmod600(String path) async {
  final result = await Process.run('chmod', ['600', path]);
  if (result.exitCode != 0) {
    throw FileSystemException('chmod 600 failed: ${result.stderr}', path);
  }
}
