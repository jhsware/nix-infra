// Facts read on a node, and the base NixOS files that are rendered from
// them (docs/ARCHITECTURE.md "Variable Substitution").
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/types.dart';

/// The file on a node that holds its `system.stateVersion`. nix-infra writes
/// it once, when it is missing, and never changes it.
const stateVersionMarker = '/var/lib/nix-infra/state-version';

/// The Nix `system` by the machine type of `uname -m`.
const _nixSystems = {
  'x86_64': 'x86_64-linux',
  'aarch64': 'aarch64-linux',
  'arm64': 'aarch64-linux',
};

/// What the templates need to know about a node. See [readNodeFacts].
class NodeFacts {
  const NodeFacts({
    required this.hwArch,
    required this.runningVersion,
    required this.stateVersion,
  });

  /// The Nix `system` of the node, such as `x86_64-linux`.
  final String hwArch;

  /// The NixOS release the node runs now, such as `25.11`.
  final String runningVersion;

  /// The content of [stateVersionMarker].
  final String stateVersion;
}

/// Whether [version] is a NixOS release, such as `25.11`.
bool isNixosRelease(String version) =>
    RegExp(r'^\d{2}\.\d{2}$').hasMatch(version);

/// Compares two NixOS releases (see [isNixosRelease]), the year first and
/// then the month: negative when [a] is older than [b], 0 when they are equal.
int compareNixosReleases(String a, String b) {
  // Both parts have two digits, so the order of the text is that order.
  assert(isNixosRelease(a) && isNixosRelease(b));
  return a.compareTo(b);
}

/// The Nix `system` of [machine], the output of `uname -m`. Throws a
/// [FormatException] for a machine type that nix-infra does not support.
String nixSystemFromUname(String machine) =>
    _nixSystems[machine.trim()] ??
    (throw FormatException('Unsupported machine type "${machine.trim()}" '
        '(supported: ${_nixSystems.keys.join(', ')})'));

/// The release in [nixosVersionOutput], the output of `nixos-version`:
/// `25.11.20260630.b6018f8 (Xantusia)` gives `25.11`. Throws a
/// [FormatException] when it does not start with a release.
String majorNixosVersion(String nixosVersionOutput) {
  final output = nixosVersionOutput.trim();
  final version = output.split('.').take(2).join('.');
  if (!isNixosRelease(version)) {
    throw FormatException('Unexpected output of nixos-version: "$output"');
  }
  return version;
}

/// The script of [readNodeFacts]. It prints `uname -m`, `nixos-version` and
/// the content of [stateVersionMarker], one per line, and writes the marker
/// first when it is missing or empty.
///
/// For a machine type or a version that [parseNodeFacts] refuses it does not
/// write the marker: it ends after the first two lines, and [parseNodeFacts]
/// throws the error.
final nodeFactsScript = '''
set -e
machine=\$(uname -m)
version=\$(nixos-version)
echo "\$machine"
echo "\$version"
marker=$stateVersionMarker
if [ ! -s "\$marker" ]; then
  case "\$machine" in ${_nixSystems.keys.join('|')}) ;; *) exit 0 ;; esac
  release=\$(echo "\$version" | cut -d. -f1,2)
  case "\$release" in [0-9][0-9].[0-9][0-9]) ;; *) exit 0 ;; esac
  mkdir -p "\$(dirname "\$marker")"
  echo "\$release" > "\$marker"
fi
cat "\$marker"
''';

/// Parses [output], what [nodeFactsScript] printed. Throws a
/// [FormatException] for a machine type, version or marker that is not valid.
NodeFacts parseNodeFacts(String output) {
  final lines = const LineSplitter().convert(output);
  final hwArch = nixSystemFromUname(lines.isEmpty ? '' : lines[0]);
  final runningVersion = majorNixosVersion(lines.length < 2 ? '' : lines[1]);
  final stateVersion = lines.skip(2).join('\n').trim();
  if (!isNixosRelease(stateVersion)) {
    throw FormatException('$stateVersionMarker holds "$stateVersion", which '
        'is not a NixOS release such as "25.11". nix-infra never changes an '
        'existing marker: correct the file on the node');
  }
  return NodeFacts(
      hwArch: hwArch,
      runningVersion: runningVersion,
      stateVersion: stateVersion);
}

/// Reads the facts of [node] over SSH, and writes [stateVersionMarker] with
/// the release the node runs when the marker is missing.
///
/// Throws an [Exception] that names the node when the command fails or a
/// fact is not valid.
Future<NodeFacts> readNodeFacts(Directory workingDir, ClusterNode node) async {
  final result =
      await runCommandOverSshWithStatus(workingDir, node, nodeFactsScript);
  if (!result.succeeded) {
    throw Exception('Reading the node facts failed on ${node.name} '
        '(${result.exitText}):\n${result.output.trim()}');
  }
  try {
    return parseNodeFacts(result.output);
  } on FormatException catch (e) {
    throw Exception('Cannot deploy to ${node.name}: ${e.message}');
  }
}

/// Renders the base NixOS files of [node] from the templates in
/// [workingDir], as a deploy writes them. The keys are the remote paths.
Future<Map<String, String>> renderBaseNixFiles(
  Directory workingDir,
  ClusterNode node, {
  required String nixVersion,
  required NodeFacts facts,
}) async {
  Future<String> render(String name, Map<String, String> substitutions) async {
    final file = File('${workingDir.path}/$name');
    return substitute(await file.readAsString(), substitutions,
        isNix: true, source: file.path);
  }

  return {
    '/etc/nixos/configuration.nix': await render('configuration.nix', {
      'sshKey': await publicKeyOf(workingDir, node),
      'nodeName': node.name,
      'nixVersion': nixVersion,
      'stateVersion': facts.stateVersion,
    }),
    '/etc/nixos/flake.nix': await render('flake.nix', {
      'nixVersion': nixVersion,
      'nodeName': node.name,
      'hwArch': facts.hwArch,
    }),
  };
}

/// Reads the facts of each of [nodes] and renders its base NixOS files
/// ([renderBaseNixFiles]), by the name of the node. Waits until the SSH port
/// of a node answers.
///
/// Without [nixVersion] each node keeps the release it runs.
///
/// The deploys call this for all nodes before they write a file, so a node
/// with an unsupported machine type or a bad marker stops the command first.
Future<Map<String, Map<String, String>>> prepareBaseNixFiles(
  Directory workingDir,
  Iterable<ClusterNode> nodes, {
  String? nixVersion,
}) async =>
    Map.fromEntries(await Future.wait(nodes.map((node) async {
      // A key that is not available stops here: the node is not contacted.
      await publicKeyOf(workingDir, node);

      final connection = await waitAndGetSshConnection(node);
      connection.destroy();
      final facts = await readNodeFacts(workingDir, node);
      return MapEntry(
          node.name,
          await renderBaseNixFiles(workingDir, node,
              nixVersion: nixVersion ?? facts.runningVersion, facts: facts));
    })));

/// Writes [files], the text of each file by its remote path.
Future<void> sftpWriteAll(SftpClient sftp, Map<String, String> files) async {
  for (final MapEntry(key: remotePath, value: contents) in files.entries) {
    await sftpWrite(sftp, contents, remotePath);
  }
}
