import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/control_node.dart' show etcdClusterExpression;
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/etcd_command.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/node_facts.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:dartssh2/dartssh2.dart';

Future<Iterable<String>> getTrustedKeys(
    Directory workingDir, String secretsPwd) async {
  final secretsDir = Directory('${workingDir.path}/secrets');
  if (!secretsDir.existsSync()) {
    return [];
  }

  List<String> trustedKeys = [];
  for (final file in secretsDir.listSync()) {
    if (file is File) {
      final filename = file.path.split('/').last;
      if (filename.startsWith('nix-store.trusted-public-keys')) {
        trustedKeys.add(await readSecret(workingDir, secretsPwd, filename));
      }
    }
  }
  return trustedKeys;
}

/// The value of `[%%nix-store.trusted-public-keys%%]`: a Nix list with each
/// of [trustedKeys] as a string.
String trustedKeysExpression(Iterable<String> trustedKeys) {
  // The keys are read from secret files: an error does not show them.
  final keys = trustedKeys.map((key) => nixStringLiteral(key,
      what: 'nix-store.trusted-public-keys', secret: true));
  return '[ ${keys.join(' ')} ]';
}

/// Scan a file for [%%secrets.netrc/<name>%%] patterns and return the names.
///
/// Reads the file locally and runs substitute() with empty substitutions
/// just to extract the netrc secret names. This is used by deployMachine()
/// which needs to know about netrc secrets without deploying the file.
/// In a `.nix` file the placeholders in comments are not counted.
List<String> scanForNetrcSecrets(String filePath) {
  final file = File(filePath);
  if (!file.existsSync()) return [];

  final contents = file.readAsStringSync();
  final expectedNetrcSecrets = <String>[];
  substitute(contents, {},
      expectedNetrcSecrets: expectedNetrcSecrets,
      isNix: filePath.endsWith('.nix'));
  return expectedNetrcSecrets;
}

/// The shell commands that decrypt each netrc secret in /root/secrets and
/// append it to /run/keys/combined-netrc.
///
/// The deployed values have no final line break (readSecret returns the
/// value as process_run `outText` did), so a line break is written after
/// each entry. Otherwise two entries would join on one line. Blank lines
/// are allowed in netrc.
String buildNetrcDecryptCommands(List<String> netrcSecretNames) =>
    netrcSecretNames
        .map((name) =>
            'systemd-creds decrypt ${_remoteSecretPath(name)} -'
            ' >> /run/keys/combined-netrc'
            ' && echo >> /run/keys/combined-netrc')
        .join('\n');

/// The path of the secret [name] on a node, as one word of the shell.
String _remoteSecretPath(String name) =>
    shellQuote('/root/secrets/$name', what: 'secret name');

/// The shell script of [bootstrapNetrcOnRemote] for [netrcSecretNames].
///
/// It stops with a non-zero exit status at the first step that fails. A
/// secret that is not in /root/secrets is skipped: the deployment has
/// already printed a warning for it and continues without it.
String buildNetrcBootstrapScript(List<String> netrcSecretNames) {
  // `set -e` does not stop at a failure before the `&&` of the decrypt
  // commands, so each of them has its own `|| exit 1`.
  final decryptCmds = netrcSecretNames.map((name) => '''
    if [ -e ${_remoteSecretPath(name)} ]; then
      ${buildNetrcDecryptCommands([name])} || exit 1
    fi''').join('\n');
  return '''
    set -e
    mkdir -p /run/keys
    rm -f /run/keys/combined-netrc
    touch /run/keys/combined-netrc
$decryptCmds
    chmod 0400 /run/keys/combined-netrc

    # Ensure nix.conf has the netrc-file setting.
    # On first deploy, the NixOS config hasn't been applied yet so
    # nix.settings.netrc-file isn't in nix.conf. We add it manually
    # so the nix-daemon can authenticate HTTPS requests.
    # After nixos-rebuild succeeds, NixOS manages nix.conf declaratively.
    NIX_CONF=\$(readlink -f /etc/nix/nix.conf || echo /etc/nix/nix.conf)
    if [ -L /etc/nix/nix.conf ]; then
      cp "\$NIX_CONF" /etc/nix/nix.conf.tmp
      rm /etc/nix/nix.conf
      mv /etc/nix/nix.conf.tmp /etc/nix/nix.conf
    fi
    if ! grep -q 'netrc-file' /etc/nix/nix.conf 2>/dev/null; then
      echo 'netrc-file = /run/keys/combined-netrc' >> /etc/nix/nix.conf
    fi

    # Restart nix-daemon so it picks up the netrc file and setting.
    systemctl restart nix-daemon
  ''';
}

/// Bootstrap netrc credentials on a remote node.
///
/// Decrypts the specified secrets from /root/secrets/ and combines them
/// into /run/keys/combined-netrc. Then restarts the nix-daemon so it
/// picks up the netrc file via nix.settings.netrc-file which is already
/// configured in the NixOS configuration but wasn't active when the
/// daemon first started (before the netrc file existed).
///
/// This must be called AFTER the secrets have been deployed to
/// /root/secrets/ (via [deploySecretsOnNode]). Throws an [Exception] that
/// names the node when a step of the script fails
/// ([buildNetrcBootstrapScript]).
Future<void> bootstrapNetrcOnRemote(
  SSHClient sshClient,
  String nodeName,
  List<String> netrcSecretNames, {
  bool debug = false,
}) async {
  if (netrcSecretNames.isEmpty) return;

  if (debug) echoDebug("Bootstrap netrc on $nodeName");
  if (debug) echoDebug('Netrc secrets: $netrcSecretNames');

  await runOrThrow(sshClient, buildNetrcBootstrapScript(netrcSecretNames),
      nodeName: nodeName, step: 'The netrc bootstrap');

  if (debug) echoDebug("Netrc bootstrap complete on $nodeName");
}

Future<void> deployMachine(
  Directory workingDir,
  Iterable<ClusterNode> nodes, {
  String? nixVersion,
  required String nodeType,
  required String secretsPwd,
  bool debug = false,
}) async {
  // Checked and rendered for every node before anything is written.
  // When no version is given, each node keeps the version it is currently
  // running, so an update never changes the NixOS version as a side
  // effect. Only provision/init-machine and upgrade-nixos (which pass
  // an explicit version) change it.
  final baseFiles =
      await prepareBaseNixFiles(workingDir, nodes, nixVersion: nixVersion);

  final deployments = nodes.map((node) async {
    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);
    final sftp = await sshClient.sftp();

    // Deploy base NixOS configuration (configuration.nix and flake.nix)
    await sftpWriteAll(sftp, baseFiles[node.name]!);

    await sftpSend(
        sftp, '${workingDir.path}/$nodeType', '/etc/nixos/cluster_node.nix');

    // Create modules directory
    await sftpMkDir(sftp, '/etc/nixos/modules');
    await sftpMkDir(sftp, '/etc/nixos/app_modules');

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

/// Sends the base configuration, the node type and the modules to [nodes].
///
/// [cluster] is not used: the node type has no placeholders for addresses.
Future<void> deployClusterNode(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
  Iterable<ClusterNode> nodes, {
  required String nixVersion,
  required String nodeType,
  required Iterable<ClusterNode> ctrlNodes,
  required String secretsPwd,
}) async {
  // Placeholders of the node type that are Nix code.
  final nixExpressions = {
    'etcdCluster': etcdClusterExpression(ctrlNodes),
    // The cache key for nix-store
    'nix-store.trusted-public-keys':
        trustedKeysExpression(await getTrustedKeys(workingDir, secretsPwd)),
  };

  // Checked and rendered for every node before anything is written.
  final baseFiles =
      await prepareBaseNixFiles(workingDir, nodes, nixVersion: nixVersion);

  final deployments = nodes.map((node) async {
    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);
    final sftp = await sshClient.sftp();

    // configuration.nix (imports the node type, sent below) and flake.nix
    await sftpWriteAll(sftp, baseFiles[node.name]!);

    await sftpSend(
        sftp, '${workingDir.path}/$nodeType', '/etc/nixos/cluster_node.nix',
        nixExpressions: nixExpressions);

    // Create modules directory
    await sftpMkDir(sftp, '/etc/nixos/modules');
    await sftpMkDir(sftp, '/etc/nixos/app_modules');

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

/// What `deploy-apps` writes to one node, prepared locally before anything
/// is sent (see [prepareAppDeployment]).
class AppDeployment {
  const AppDeployment({
    required this.node,
    required this.nodeConfig,
    required this.expectedSecrets,
    required this.expectedNetrcSecrets,
    required this.secrets,
  });

  final ClusterNode node;

  /// `nodes/<name>.nix` with the placeholders replaced, or null when the
  /// node has no such file.
  final String? nodeConfig;

  /// The names of the secrets that [nodeConfig] refers to, each once. Null
  /// when the node has no such file: it is not known which secrets it uses.
  final List<String>? expectedSecrets;

  /// The names of the netrc secrets (also in [expectedSecrets]), each once.
  final List<String> expectedNetrcSecrets;

  /// The secret values by name. A secret that is missing locally is not
  /// here, but its name is in [expectedSecrets].
  final Map<String, String> secrets;
}

/// Prepares the deployment of the apps on [node] without contacting it.
///
/// Replaces the placeholders in `<configDir>/nodes/<name>.nix` with
/// [substitutions], the `localhost.*` values of [node] and [nixExpressions]
/// (values that are Nix code, see [substitute]; placeholders in Nix comments
/// are left alone), checks the names of the secrets it refers to, and reads
/// and decrypts those secrets, with [secretSubstitutions] replaced in their
/// values.
///
/// Throws [InvalidSecretName] (naming the file) for a `[%%secrets/<name>%%]`
/// placeholder with an invalid name, [UnsafeValueException] (naming the
/// placeholder and the file) for a value that cannot be used where its
/// placeholder stands, and the errors of [loadSecretsForDeploy] for a secret
/// that cannot be read.
Future<AppDeployment> prepareAppDeployment(
  Directory workingDir,
  ClusterNode node, {
  required Directory configDir,
  required String secretsPwd,
  required Map<String, String> substitutions,
  required Map<String, String> secretSubstitutions,
  Map<String, String> nixExpressions = const {},
}) async {
  final nodeSubstitutions = {
    ...substitutions,
    'localhost.hostname': node.name,
    'localhost.ipv4': node.ipAddr,
    'localhost.overlayIp': substitutions['${node.name}.overlayIp'] ??
        '-- overlayIp not found in etcd --',
  };

  final expectedSecrets = <String>[];
  final expectedNetrcSecrets = <String>[];
  String? nodeConfig;
  final nodeConfigFile = File('${configDir.path}/nodes/${node.name}.nix');
  if (nodeConfigFile.existsSync()) {
    nodeConfig = substitute(
      await nodeConfigFile.readAsString(),
      nodeSubstitutions,
      nixExpressions: nixExpressions,
      expectedSecrets: expectedSecrets,
      expectedNetrcSecrets: expectedNetrcSecrets,
      isNix: true,
      source: nodeConfigFile.path,
    );
  } else {
    echo('WARNING! The configuration of ${node.name} does not exist: '
        '${nodeConfigFile.path}. No secret is deployed to the node, and none '
        'is removed from it.');
  }

  for (final name in expectedSecrets) {
    if (!isValidSecretName(name)) {
      throw InvalidSecretName(name, source: nodeConfigFile.path);
    }
  }

  final secrets = await loadSecretsForDeploy(
    workingDir,
    secretsPwd,
    expectedSecrets,
    nodeName: node.name,
    substitutions: secretSubstitutions,
  );

  return AppDeployment(
    node: node,
    nodeConfig: nodeConfig,
    expectedSecrets:
        nodeConfig == null ? null : expectedSecrets.toSet().toList(),
    expectedNetrcSecrets: expectedNetrcSecrets.toSet().toList(),
    secrets: secrets,
  );
}

/// The files and folders in [appModulesDir], each folder before its
/// contents, in the order that `deploy-apps` sends them.
List<FileSystemEntity> _appModuleEntries(Directory appModulesDir) {
  final entries = <FileSystemEntity>[];
  final queue = appModulesDir.listSync();
  while (queue.isNotEmpty) {
    final item = queue.removeAt(0);
    if (item is File) {
      entries.add(item);
    } else if (item is Directory) {
      entries.add(item);
      queue.addAll(item.listSync());
    }
  }
  return entries;
}

/// Deploys the apps on [nodes]: their secrets, the app modules and their
/// node configuration (`nodes/<name>.nix`, from [testDir] when given).
///
/// Every node is prepared locally first (see [prepareAppDeployment]), so an
/// invalid secret name or a secret that cannot be read stops the command
/// before any node is changed. Then each node gets, in this order: its
/// secrets, the netrc bootstrap, the app modules and its node configuration.
/// The configuration is written after the files it uses, so a deployment that
/// fails part way does not leave a configuration that refers to files that
/// are not there.
///
/// Returns the secrets that each node uses now. The secrets that it no longer
/// uses are still there, because the running configuration may need them:
/// pass the result to `rebuildAndRemoveUnusedSecrets`
/// (lib/secret_cleanup.dart), which removes them after the rebuild.
Future<ExpectedSecrets> deployAppsOnNode(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
  Iterable<ClusterNode> nodes, {
  required String secretsPwd,
  bool debug = false,
  bool overlayNetwork = true,
  // If we are running a test, we add a test directory that contains separate node configurations
  Directory? testDir,
}) async {
  // Placeholders in node configurations and in secret values: the IP and
  // overlay IP of each node.
  final substitutions = Map.fromEntries(
      cluster.map((node) => MapEntry('${node.name}.ipv4', node.ipAddr)));

  if (overlayNetwork) {
    final overlayMeshIps = await getOverlayMeshIps(workingDir, cluster);
    for (final entry in overlayMeshIps.entries) {
      substitutions['${entry.key}.overlayIp'] = entry.value;
    }
  }

  // Only in node configurations: the cache key for nix-store.
  final nixExpressions = {
    'nix-store.trusted-public-keys':
        trustedKeysExpression(await getTrustedKeys(workingDir, secretsPwd)),
  };

  // 1. Prepare locally. Nothing has been written to a node yet.
  final appModulesDir = Directory('${workingDir.path}/app_modules');
  final appModules = _appModuleEntries(appModulesDir);
  final deployments = await Future.wait(nodes.map((node) =>
      prepareAppDeployment(
        workingDir,
        node,
        configDir: testDir ?? workingDir,
        secretsPwd: secretsPwd,
        substitutions: substitutions,
        nixExpressions: nixExpressions,
        secretSubstitutions: substitutions,
      )));

  // 2. Write to the nodes.
  await Future.wait(deployments.map((deployment) async {
    final node = deployment.node;
    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);
    try {
      await deploySecretsOnNode(
          workingDir, node, deployment.secrets, sshClient,
          debug: debug);

      // Bootstrap netrc: the secrets were deployed above, now decrypt and
      // combine them for the upcoming nixos-rebuild.
      await bootstrapNetrcOnRemote(
          sshClient, node.name, deployment.expectedNetrcSecrets,
          debug: debug);

      final sftp = await sshClient.sftp();
      try {
        // Send app modules to the node recursively
        await sftpMkDir(sftp, '/etc/nixos/app_modules');
        for (final item in appModules) {
          final itemRelPath = item.path.replaceFirst(appModulesDir.path, '');
          if (item is File) {
            await sftpSend(
                sftp, item.path, '/etc/nixos/app_modules$itemRelPath');
          } else {
            await sftpMkDir(sftp, '/etc/nixos/app_modules$itemRelPath');
          }
        }

        // The node configuration imports the app modules: write it after
        // them.
        final nodeConfig = deployment.nodeConfig;
        if (nodeConfig != null) {
          await sftpWrite(sftp, nodeConfig, '/etc/nixos/${node.name}.nix');
        }
      } finally {
        await closeSftpQuietly(sftp);
      }
    } finally {
      await closeSshQuietly(sshClient);
    }
  }));

  return {
    for (final deployment in deployments)
      deployment.node.name: deployment.expectedSecrets,
  };
}

/// The command that registers [node], with the names of its [services], in
/// etcd on [ctrlNode]. It runs on [node].
String registerNodeCommand(
  ClusterNode node, {
  required ClusterNode ctrlNode,
  required List<String> services,
}) =>
    etcdctlCommand(node.name, [
      etcdEndpointOption(ctrlNode),
      'put',
      '/cluster/nodes/${node.name}',
      jsonEncode({
        'name': node.name,
        'ipv4': node.ipAddr,
        'services': services,
      }),
    ]);

Future<void> registerClusterNode(
  Directory workingDir,
  Iterable<ClusterNode> nodes, {
  required Iterable<ClusterNode> ctrlNodes,
  required List<String> services,
}) async {
  final registrations = nodes.map((node) async {
    final command = registerNodeCommand(node,
        ctrlNode: ctrlNodes.first, services: services);
    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);
    try {
      await runOrThrow(sshClient, command,
          nodeName: node.name, step: 'The registration with etcd');
    } finally {
      await closeSshQuietly(sshClient);
    }
    echo('Registered ${node.name} with etcd');
  });

  await Future.wait(registrations);
}

/// The script that removes [node] from etcd on [ctrlNode] and stops its
/// overlay network. It runs on [node].
String unregisterNodeScript(ClusterNode node,
    {required ClusterNode ctrlNode}) {
  final delete = etcdctlCommand(node.name, [
    etcdEndpointOption(ctrlNode),
    'del',
    '/cluster/nodes/${node.name}',
  ]);
  return '$delete\nsystemctl stop flannel';
}

Future<void> unregisterClusterNode(
    Directory workingDir, Iterable<ClusterNode> nodes,
    {required Iterable<ClusterNode> ctrlNodes}) async {
  final registrations = nodes.map((node) async {
    final script = unregisterNodeScript(node, ctrlNode: ctrlNodes.first);
    final SSHSocket connection =
        await waitAndGetSshConnection(node, maxTries: 5);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);

    await sshClient.run(script);
    await closeSshQuietly(sshClient);
    echo('Unregistered ${node.name} from etcd');
  });

  await Future.wait(registrations);
}

Future<void> triggerConfdUpdate(
    Directory workingDir, Iterable<ClusterNode> nodes) async {
  final triggers = nodes.map((node) async {
    final SSHSocket connection =
        await waitAndGetSshConnection(node, maxTries: 5);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);

    await sshClient.run('systemctl restart confd');
    await closeSshQuietly(sshClient);
    echo('Regenerated confd templates for ${node.name}');
  });

  await Future.wait(triggers);
}
