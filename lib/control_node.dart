import 'dart:io';

import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/node_facts.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:dartssh2/dartssh2.dart';

/// The value of `[%%etcdCluster%%]` in the node types: a Nix expression with
/// the name and the address of each of [ctrlNodes], the elements of a list.
String etcdClusterExpression(Iterable<ClusterNode> ctrlNodes) => ctrlNodes
    .map((node) =>
        '{ name = ${nixStringLiteral(node.name, what: 'node name')};'
        ' ip = ${nixStringLiteral(node.ipAddr, what: 'address of ${node.name}')}; }')
    .join(' ');

Future<void> deployControlNode(
    Directory workingDir, Iterable<ClusterNode> ctrlNodes,
    {required String nixVersion, required String clusterUuid}) async {
  final etcdCluster = etcdClusterExpression(ctrlNodes);

  // Checked and rendered for every node before anything is written.
  final baseFiles =
      await prepareBaseNixFiles(workingDir, ctrlNodes, nixVersion: nixVersion);

  final deployments = ctrlNodes.map((node) async {
    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient = await getSshClient(workingDir, node, connection);
    final sftp = await sshClient.sftp();

    // configuration.nix (imports control_node.nix, sent below) and flake.nix
    await sftpWriteAll(sftp, baseFiles[node.name]!);

    await sftpSend(sftp, '${workingDir.path}/node_types/control_node.nix',
        '/etc/nixos/control_node.nix',
        substitutions: {'etcdClusterToken': clusterUuid},
        nixExpressions: {'etcdCluster': etcdCluster});

    // Create modules directory
    await sftpMkDir(sftp, '/etc/nixos/modules');

    // Send modules to the node
    final modulesDir = Directory('${workingDir.path}/modules');
    for (final file in modulesDir.listSync()) {
      if (file is File) {
        await sftpSend(
            sftp, file.path, '/etc/nixos/modules/${file.path.split('/').last}');
      }
    }

    await closeSshQuietly(sshClient, sftp: sftp);
  });

  await Future.wait(deployments);
}
