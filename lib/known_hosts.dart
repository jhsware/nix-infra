import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart'
    show
        SSHHostkeyType,
        SSHKnownHosts,
        SSHKnownHostsEntry,
        SSHKnownHostStatus;
import 'package:path/path.dart' as p;

import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart' show stderrLog;
import 'package:nix_infra/ssh_agent.dart' show sshKeyFingerprint;
import 'package:nix_infra/ssh_key_errors.dart' show unwrapSshError;
import 'package:nix_infra/types.dart';

// The host keys of the machines of a project: `<project>/known_hosts`, in the
// format of OpenSSH, by the address of the machine. The connections of
// dartssh2 (lib/ssh.dart) and the program `ssh` (lib/ssh_identity.dart) use
// the same file. The `known_hosts` of the user is neither read nor written.
//
// No text here names the folder of the project: MCP tool results show them.

/// What happens at the first connection to a machine, when no host key is
/// recorded for its address. A key that differs from the recorded one is
/// refused in both modes.
enum HostKeyMode {
  /// The key is recorded, and its fingerprint printed: the command line.
  record,

  /// The connection is refused, and nothing is written: the MCP servers.
  strict,
}

/// The mode of every connection of this process. Set it before the first
/// connection.
HostKeyMode hostKeyMode = HostKeyMode.record;

/// Where the line about a newly recorded host key is written. Tests can
/// replace it to capture the output.
void Function(String message) hostKeySink = stderrLog;

/// The type (`ssh-ed25519`) and the fingerprint (`SHA256:...`) of a host key.
typedef HostKeyInfo = ({String type, String fingerprint});

/// A connection was refused because of the host key of the machine, before
/// the login. [toString] is [message].
sealed class HostKeyException implements Exception {
  const HostKeyException();

  String get message;

  @override
  String toString() => message;
}

/// The machine offers another host key than the recorded one.
final class HostKeyMismatchException extends HostKeyException {
  const HostKeyMismatchException(
    this.nodeName,
    this.address, {
    required this.recorded,
    required this.offered,
    this.revoked = false,
  });

  final String nodeName;
  final String address;

  /// The keys that are recorded for [address].
  final List<HostKeyInfo> recorded;
  final HostKeyInfo offered;

  /// Whether a `@revoked` line of the file has the offered key.
  final bool revoked;

  @override
  String get message => [
        revoked
            ? 'The host key of $nodeName ($address) is marked as revoked in '
                'known_hosts.'
            : 'The host key of $nodeName ($address) has changed.',
        for (final key in recorded) 'Recorded: ${_show(key)}',
        'Offered:  ${_show(offered)}',
        'Either the machine was reinstalled, or someone between this computer '
            'and the machine answers in its place. nix-infra did not log in.',
        if (!revoked)
          'Compare the offered fingerprint with the console of the provider. '
              'If the machine was reinstalled, forget the old key: '
              '${_command('forget-host', nodeName)}',
      ].join('\n');
}

/// No host key is recorded for the machine, in [HostKeyMode.strict].
final class HostKeyUnknownException extends HostKeyException {
  const HostKeyUnknownException(this.nodeName, this.address, {this.offered});

  final String nodeName;
  final String address;

  /// The key of the machine; null when it was not contacted.
  final HostKeyInfo? offered;

  @override
  String get message => [
        'No host key is recorded for $nodeName. '
            'Run: ${_command('record-host', nodeName)}',
        if (offered case final key?)
          'The machine at $address offered: ${_show(key)}'
        else
          'The address of the machine is $address.',
      ].join('\n');
}

/// The file `known_hosts` of the project cannot be used.
final class KnownHostsFileException extends HostKeyException {
  const KnownHostsFileException(this.problem, {this.line});

  final String problem;

  /// The number of the line, from 1.
  final int? line;

  @override
  String get message => 'The file known_hosts of the project cannot be used: '
      '${line == null ? '' : 'line $line '}$problem';
}

String _show(HostKeyInfo key) => '${key.fingerprint} (${key.type})';

String _command(String command, String nodeName) {
  final target = RegExp(r'^[\w.-]+$').hasMatch(nodeName)
      ? nodeName
      : "'${nodeName.replaceAll("'", r"'\''")}'";
  return 'nix-infra ssh-key $command --target=$target';
}

/// The error about a host key in [error], an error of a connection, or null.
/// Looks inside the errors of dartssh2 that wrap another error.
HostKeyException? hostKeyErrorOf(Object error) =>
    switch (unwrapSshError(error)) {
      final HostKeyException e => e,
      _ => null,
    };

/// The file with the host keys of the project [workingDir].
File knownHostsFile(Directory workingDir) =>
    File(p.normalize(p.join(workingDir.absolute.path, 'known_hosts')));

/// The name of the address of [node] in the file, as `ssh` writes it: an IPv6
/// address in its short form.
String _hostOf(ClusterNode node) {
  final host = checkHost(
      node.ipAddr, 'the address of ${quoteForMessage(node.name)}');
  final address = InternetAddress.tryParse(host);
  return address == null
      ? host
      : InternetAddress.fromRawAddress(address.rawAddress).address;
}

HostKeyInfo _infoOf(SSHKnownHostsEntry entry) =>
    (type: entry.keyType, fingerprint: sshKeyFingerprint(entry.hostKey));

/// A key as a line of the file for [host], and what it holds.
(String, HostKeyInfo) _lineOf(String host, Uint8List hostKey, int port) {
  final line = SSHKnownHosts.line(host, hostKey, port: port);
  return (line, _infoOf(SSHKnownHosts.parse(line).entries.single));
}

/// The text of the file; empty when it does not exist.
String _readText(Directory workingDir) {
  final file = knownHostsFile(workingDir);
  try {
    return file.readAsStringSync();
  } on FileSystemException catch (e) {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return '';
    }
    throw KnownHostsFileException('it cannot be read (${_reason(e)})');
  }
}

String _reason(FileSystemException error) =>
    error.osError?.message ?? error.message;

final _hashedHost = RegExp(r'^\|1\|[A-Za-z0-9+/]{27}=\|[A-Za-z0-9+/]{27}=$');

/// Parses the text of the file. `ssh` and dartssh2 skip a line that they
/// cannot read; then a recorded machine would look like a new one, so that is
/// an error here.
SSHKnownHosts _parse(String text) {
  for (final (index, line) in text.split('\n').indexed) {
    final content = line.trim();
    if (content.isEmpty || content.startsWith('#')) continue;
    final entry = SSHKnownHosts.parse(line).entries.firstOrNull;
    if (entry == null ||
        entry.hostPatterns.any(
            (host) => host.startsWith('|') && !_hashedHost.hasMatch(host))) {
      throw KnownHostsFileException(
          'is not "<address> <key type> <key>". Correct or remove it.',
          line: index + 1);
    }
  }
  return SSHKnownHosts.parse(text);
}

/// The host keys of the project [workingDir]; empty when the file does not
/// exist. Throws a [KnownHostsFileException] when the file cannot be read, or
/// has a line that cannot be read.
SSHKnownHosts readKnownHosts(Directory workingDir) =>
    _parse(_readText(workingDir));

List<HostKeyInfo> _recordedIn(SSHKnownHosts hosts, String host, int port) => [
      for (final entry in hosts.entries)
        if (entry.marker == null && entry.matches(host, port: port))
          _infoOf(entry),
    ];

/// The keys that count for a connection to [port]: as `verify` of dartssh2
/// does, those of the address without a port when that port has none.
List<HostKeyInfo> _recordedFor(SSHKnownHosts hosts, String host, int port) {
  final keys = _recordedIn(hosts, host, port);
  return keys.isEmpty && port != 22 ? _recordedIn(hosts, host, 22) : keys;
}

/// The host keys that are recorded for the address of [node].
List<HostKeyInfo> recordedHostKeys(Directory workingDir, ClusterNode node,
        {int port = 22}) =>
    _recordedFor(readKnownHosts(workingDir), _hostOf(node), port);

/// The host key algorithms to ask [node] for: the types of its recorded keys
/// first, so that a machine with several keys offers a recorded one, then
/// Ed25519, ECDSA and RSA.
List<SSHHostkeyType> hostKeyAlgorithmsFor(
        Directory workingDir, ClusterNode node, {int port = 22}) =>
    readKnownHosts(workingDir)
        .hostKeyAlgorithms(_hostOf(node), port: port, algorithms: const [
      SSHHostkeyType.ed25519,
      SSHHostkeyType.ecdsa256,
      SSHHostkeyType.ecdsa384,
      SSHHostkeyType.ecdsa521,
      SSHHostkeyType.rsaSha512,
      SSHHostkeyType.rsaSha256,
    ]);

/// Throws a [HostKeyUnknownException] in [HostKeyMode.strict] when no host key
/// is recorded for [node]. Called before a connection is made, so that such a
/// machine is not contacted.
void requireRecordedHost(Directory workingDir, ClusterNode node,
    {int port = 22}) {
  if (hostKeyMode == HostKeyMode.strict &&
      recordedHostKeys(workingDir, node, port: port).isEmpty) {
    throw HostKeyUnknownException(node.name, _hostOf(node));
  }
}

/// Whether [hostKey] is the recorded key of [node]; false when none is
/// recorded. Throws a [HostKeyMismatchException] when another key is.
bool _isKnown(SSHKnownHosts hosts, ClusterNode node, Uint8List hostKey,
    {required int port}) {
  final host = _hostOf(node);
  final status = hosts.verify(host, hostKey, port: port);
  return switch (status) {
    SSHKnownHostStatus.known => true,
    SSHKnownHostStatus.unknown => false,
    SSHKnownHostStatus.changed ||
    SSHKnownHostStatus.revoked =>
      throw HostKeyMismatchException(node.name, host,
          recorded: _recordedFor(hosts, host, port),
          offered: _lineOf(host, hostKey, port).$2,
          revoked: status == SSHKnownHostStatus.revoked),
  };
}

/// Checks [hostKey] (the key blob), which [node] offers, against the recorded
/// key. Returns when they are the same.
///
/// Without a recorded key: records it and prints its fingerprint, or throws a
/// [HostKeyUnknownException] in [HostKeyMode.strict]. Throws a
/// [HostKeyMismatchException] when another key is recorded, and a
/// [KnownHostsFileException] when the file cannot be used.
Future<void> checkHostKey(
    Directory workingDir, ClusterNode node, Uint8List hostKey,
    {int port = 22}) async {
  if (_isKnown(readKnownHosts(workingDir), node, hostKey, port: port)) return;
  if (hostKeyMode == HostKeyMode.strict) {
    final host = _hostOf(node);
    throw HostKeyUnknownException(node.name, host,
        offered: _lineOf(host, hostKey, port).$2);
  }
  final (:key, :added) =
      await recordHostKey(workingDir, node, hostKey, port: port);
  if (added) reportRecordedHostKey(node, key);
}

/// Prints that [key] is recorded as the host key of [node].
void reportRecordedHostKey(ClusterNode node, HostKeyInfo key) =>
    hostKeySink('Recorded the host key of ${node.name} (${node.ipAddr}) in '
        'known_hosts: ${_show(key)}');

/// Records [hostKey] (the key blob) for the address of [node], in both modes.
/// `added` is false when it was recorded already.
///
/// Throws a [HostKeyMismatchException] when another key is recorded: forget
/// that one first ([forgetHostKeys]).
Future<({HostKeyInfo key, bool added})> recordHostKey(
        Directory workingDir, ClusterNode node, Uint8List hostKey,
        {int port = 22}) =>
    _locked(workingDir, () {
      final text = _readText(workingDir);
      final (line, key) = _lineOf(_hostOf(node), hostKey, port);
      if (_isKnown(_parse(text), node, hostKey, port: port)) {
        return (key: key, added: false);
      }
      final lineBreak = text.isEmpty || text.endsWith('\n') ? '' : '\n';
      _replace(workingDir, '$text$lineBreak$line\n');
      return (key: key, added: true);
    });

/// Removes the keys that are recorded for the address of [node], and returns
/// them. A line that names other addresses too is removed as a whole, as
/// `ssh-keygen -R` does. Comments and `@` lines stay.
Future<List<HostKeyInfo>> forgetHostKeys(Directory workingDir, ClusterNode node,
    {int port = 22}) async {
  // No lock file in a project without host keys.
  if (recordedHostKeys(workingDir, node, port: port).isEmpty) return const [];
  return _locked(workingDir, () {
    final text = _readText(workingDir);
    final host = _hostOf(node);
    final recorded = _recordedIn(_parse(text), host, port);
    if (recorded.isNotEmpty) {
      _replace(workingDir, SSHKnownHosts.removeHost(text, host, port: port));
    }
    return recorded;
  });
}

/// Replaces the file in one step, so that a reader never sees a part of it.
void _replace(Directory workingDir, String text) {
  var path = knownHostsFile(workingDir).path;
  // Keep a symbolic link.
  if (FileSystemEntity.isLinkSync(path)) {
    path = File(path).resolveSymbolicLinksSync();
  }
  final temporary = File(p.join(p.dirname(path),
      '.known_hosts.${Random.secure().nextInt(1 << 32).toRadixString(16)}'));
  try {
    temporary.writeAsStringSync(text, flush: true);
    temporary.renameSync(path);
  } catch (_) {
    if (temporary.existsSync()) temporary.deleteSync();
    rethrow;
  }
}

/// The last change of a file in this process.
Future<void> _lastChange = Future.value();

/// Runs [change], a change of the file, when no other one runs.
///
/// The locks of the system are between processes only, so the changes of this
/// process wait for each other here. The lock is on a file of its own, which
/// stays: known_hosts is replaced by [_replace].
Future<T> _locked<T>(Directory workingDir, T Function() change) {
  final result = _lastChange.then((_) async {
    try {
      final lock = await File(
              p.join(knownHostsFile(workingDir).parent.path, '.known_hosts.lock'))
          .open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.blockingExclusive);
        return change();
      } finally {
        await lock.close();
      }
    } on FileSystemException catch (e) {
      throw KnownHostsFileException('it cannot be written (${_reason(e)})');
    }
  });
  _lastChange = result.then((_) {}, onError: (_) {});
  return result;
}
