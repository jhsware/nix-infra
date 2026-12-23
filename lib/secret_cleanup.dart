import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';

// What happens to the secrets in /root/secrets that the new configuration of
// a node no longer refers to. The running configuration may still use them,
// so they are removed from a node only after nixos-rebuild succeeded there.

/// The form of [nixosRebuild]: calls [onSuccess] for each node that was
/// rebuilt, and throws when the rebuild of any node failed.
typedef RebuildNodes = Future<void> Function(
    Directory workingDir, Iterable<ClusterNode> nodes,
    {void Function(ClusterNode node)? onSuccess});

/// Runs `nixos-rebuild` on [nodes] ([nixosRebuild]), and then removes the
/// unused secrets from each node where it succeeded.
///
/// [expectedSecrets] is the result of `deployAppsOnNode`. Nothing is removed
/// from a node where the rebuild failed, and nothing from a node that has no
/// names in it. An error of the removal is printed as a warning: the node
/// runs its new configuration, and the next deployment tries again.
///
/// Throws the error of [nixosRebuild]. [rebuild], [port] and [folder] are
/// seams for the tests.
Future<void> rebuildAndRemoveUnusedSecrets(
  Directory workingDir,
  Iterable<ClusterNode> nodes,
  ExpectedSecrets expectedSecrets, {
  RebuildNodes rebuild = nixosRebuild,
  int port = 22,
  String folder = remoteSecretsFolder,
}) async {
  final rebuilt = <ClusterNode>[];
  try {
    await rebuild(workingDir, nodes, onSuccess: rebuilt.add);
  } finally {
    // Also when another node failed. This does not throw, so it does not hide
    // the error of the rebuild.
    await _onNodes(
      workingDir,
      rebuilt,
      expectedSecrets,
      (sshClient, node, expected) => removeUnusedSecretsOnNode(
          sshClient, expected,
          nodeName: node.name, folder: folder),
      failure: 'The unused secrets were not removed from',
      port: port,
    );
  }
}

/// Prints which secrets on [nodes] are unused and stay there, because the
/// nodes are not rebuilt. An error is printed as a warning.
///
/// The parameters are those of [rebuildAndRemoveUnusedSecrets].
Future<void> reportUnusedSecrets(
  Directory workingDir,
  Iterable<ClusterNode> nodes,
  ExpectedSecrets expectedSecrets, {
  int port = 22,
  String folder = remoteSecretsFolder,
}) =>
    _onNodes(
      workingDir,
      nodes,
      expectedSecrets,
      (sshClient, node, expected) async {
        final unused =
            await unusedSecretsOnNode(sshClient, expected, folder: folder);
        if (unused.isEmpty) return;
        echo('These unused secrets stay on ${node.name}, because it was not '
            'rebuilt: ${unused.map(quoteForMessage).join(', ')}. The next '
            'deploy-apps with --rebuild removes them.');
      },
      failure: 'The unused secrets could not be listed on',
      port: port,
    );

/// Runs [body] for each of [nodes] whose secrets are known, in parallel. An
/// error is printed after [failure] and the name of the node.
Future<void> _onNodes(
  Directory workingDir,
  Iterable<ClusterNode> nodes,
  ExpectedSecrets expectedSecrets,
  Future<void> Function(
          SSHClient sshClient, ClusterNode node, List<String> expected)
      body, {
  required String failure,
  required int port,
}) =>
    Future.wait(nodes.map((node) async {
      final expected = expectedSecrets[node.name];
      if (expected == null) return;
      SSHClient? sshClient;
      try {
        final connection = await waitAndGetSshConnection(node, port: port);
        sshClient =
            await getSshClient(workingDir, node, connection, port: port);
        await body(sshClient, node, expected);
      } catch (error) {
        final text = '$error'.replaceFirst('Exception: ', '');
        echo('WARNING! $failure ${node.name}: $text');
      } finally {
        await closeSshQuietly(sshClient);
      }
    }));
