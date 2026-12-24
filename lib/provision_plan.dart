// What `provision` does with each name it gets: create a server, or install
// NixOS over a machine that exists.
import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/escape.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';

enum SystemKind {
  nixos,
  other,

  /// It could not be read.
  unknown,
}

/// The operating system that a machine runs.
class NodeSystem {
  const NodeSystem(this.kind, this.label);

  /// [reason] tells why the system is not known. It is put on one line,
  /// without control characters.
  NodeSystem.unknown(String reason)
      : this(SystemKind.unknown,
            'unknown system (${reason.replaceAll(_blanks, ' ').trim()})');

  static final _blanks = RegExp(r'[\s\x00-\x1F\x7F-\x9F]+');

  final SystemKind kind;

  /// For a message, safe for the terminal: the name of the system, or why it
  /// is not known.
  final String label;
}

/// The command on a machine that prints the text for [parseOsRelease].
const readOsReleaseCommand = 'cat /etc/os-release';

final _osReleaseLine = RegExp(r'^([A-Z][A-Z0-9_]*)=(.*)$');

/// The system that [text] describes, the content of `/etc/os-release`
/// (os-release(5)). Unknown when it has no `ID`.
///
/// A distribution that is built with NixOS under another name has `nixos` in
/// `ID_LIKE`, and counts as NixOS.
NodeSystem parseOsRelease(String text) {
  final fields = <String, String>{};
  for (final line in const LineSplitter().convert(text)) {
    final match = _osReleaseLine.firstMatch(line.trim());
    if (match == null) continue;
    var value = match[2]!;
    for (final quote in ['"', "'"]) {
      if (value.length >= 2 && value.startsWith(quote) && value.endsWith(quote)) {
        value = value.substring(1, value.length - 1);
        break;
      }
    }
    fields[match[1]!] = value;
  }

  final id = fields['ID'] ?? '';
  if (id.isEmpty) return NodeSystem.unknown('/etc/os-release has no ID');
  final isNixos =
      id == 'nixos' || (fields['ID_LIKE'] ?? '').split(' ').contains('nixos');
  return NodeSystem(isNixos ? SystemKind.nixos : SystemKind.other,
      quoteForMessage(fields['PRETTY_NAME'] ?? id));
}

/// Reads the system of [node] over SSH. Unknown when `/etc/os-release`
/// cannot be read there.
///
/// Throws when the node cannot be reached or refuses the login, as
/// [runCommandOverSshWithStatus]. [port] is a seam for the tests.
Future<NodeSystem> readNodeSystem(Directory workingDir, ClusterNode node,
    {int port = 22}) async {
  final result = await runCommandOverSshWithStatus(
      workingDir, node, readOsReleaseCommand,
      connectTimeout: const Duration(seconds: 10),
      maxOutputBytes: 64 * 1024,
      port: port);
  return result.succeeded
      ? parseOsRelease(result.output)
      : NodeSystem.unknown('/etc/os-release cannot be read');
}

enum ProvisionAction {
  /// Create a server, and install NixOS on it.
  create,

  /// Install NixOS over the machine, without a question.
  install,

  /// Install NixOS over the machine when the user agrees.
  ask,

  /// Stop the command.
  refuse,
}

/// What `provision` does with a name. [existing] is the system of the machine
/// with that name, or null when there is none.
///
/// A machine that runs NixOS already is refused without [reinstall], also
/// with [batch]. So is, with [batch], a machine whose system is not known: it
/// may run NixOS.
ProvisionAction provisionAction(SystemKind? existing,
        {required bool reinstall, required bool batch}) =>
    switch (existing) {
      null => ProvisionAction.create,
      SystemKind.nixos when !reinstall => ProvisionAction.refuse,
      SystemKind.unknown when batch => ProvisionAction.refuse,
      _ => batch ? ProvisionAction.install : ProvisionAction.ask,
    };

/// Why `--reinstall` may not work, and what does. nixos-infect has no support
/// for a machine that runs NixOS: it keeps the `configuration.nix`,
/// `hardware-configuration.nix` and `networking.nix` that are there.
const reinstallAdvice =
    'nixos-infect is not made for a machine that runs NixOS already: the '
    'install can fail, and it uses the old hardware-configuration.nix and '
    'networking.nix again. The safe way is to rebuild the server with Ubuntu '
    'at the provider, to run "nix-infra ssh-key forget-host --target=<name>" '
    '(its host key changes), and to provision it without --reinstall.';

/// Why `provision` stops because of [systems], the existing machines with
/// what they run, or null when it goes on. Names the machines that
/// [provisionAction] refuses.
String? provisionRefusal(Iterable<(ClusterNode, NodeSystem)> systems,
    {required bool reinstall, required bool batch}) {
  final refused = systems.where((s) =>
      provisionAction(s.$2.kind, reinstall: reinstall, batch: batch) ==
      ProvisionAction.refuse);
  if (refused.isEmpty) return null;

  final nixos = [
    for (final (node, system) in refused)
      if (system.kind == SystemKind.nixos) '${node.name} (${node.ipAddr})',
  ];
  final unknown = [
    for (final (node, system) in refused)
      if (system.kind == SystemKind.unknown)
        '${node.name} (${node.ipAddr}): ${system.label}',
  ];
  return [
    if (nixos.isNotEmpty)
      'These machines run NixOS already: ${nixos.join(', ')}. Leave them out '
          'of --node-names, or pass --reinstall to install over them. '
          '$reinstallAdvice',
    if (unknown.isNotEmpty)
      'It is not known what these machines run, so with --batch nothing is '
          'installed over them:\n  ${unknown.join('\n  ')}',
    'No machine was created or changed.',
  ].join('\n');
}
