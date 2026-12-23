import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/ssh_identity.dart';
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
      skipNixComments: filePath.endsWith('.nix'));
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
            'systemd-creds decrypt /root/secrets/$name - >> /run/keys/combined-netrc'
            ' && echo >> /run/keys/combined-netrc')
        .join('\n');

/// The shell script of [bootstrapNetrcOnRemote] for [netrcSecretNames].
///
/// It stops with a non-zero exit status at the first step that fails. A
/// secret that is not in /root/secrets is skipped: the deployment has
/// already printed a warning for it and continues without it.
String buildNetrcBootstrapScript(List<String> netrcSecretNames) {
  // `set -e` does not stop at a failure before the `&&` of the decrypt
  // commands, so each of them has its own `|| exit 1`.
  final decryptCmds = netrcSecretNames.map((name) => '''
    if [ -e "/root/secrets/$name" ]; then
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
  final deployments = nodes.map((node) async {
    final authorizedKey = await publicKeyOf(workingDir, node);

    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);
    final sftp = await sshClient.sftp();

    // When no version is given, keep the version the node is currently
    // running so an update never changes the NixOS version as a side
    // effect. Only provision/init-machine and upgrade-nixos (which pass
    // an explicit version) change it.
    // `nixos-version` prints e.g. "25.11.20260630.b6018f8 (Xantusia)";
    // the first two components are the channel version the templates need.
    final String effectiveNixVersion = nixVersion ??
        (await runCommandOverSsh(workingDir, node, 'nixos-version'))
            .trim()
            .split('.')
            .take(2)
            .join('.');

    // Deploy base NixOS configuration
    await sftpSend(sftp, '${workingDir.path}/configuration.nix',
        '/etc/nixos/configuration.nix',
        substitutions: {
          'sshKey': authorizedKey,
          'nodeName': node.name,
          'nixVersion': effectiveNixVersion,
        });

    await sftpSend(sftp, '${workingDir.path}/flake.nix', '/etc/nixos/flake.nix',
        substitutions: {
          'nixVersion': effectiveNixVersion,
          'nodeName': node.name,
          'hwArch':
              'x86_64-linux', // QUESTION: Should we read variables from target node?
        });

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


Future<void> deployClusterNode(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
  Iterable<ClusterNode> nodes, {
  required String nixVersion,
  required String nodeType,
  required Iterable<ClusterNode> ctrlNodes,
  required String secretsPwd,
}) async {
  // Create list of variable substitutions
  final substitutions = Map.fromEntries(
      cluster.map((node) => MapEntry('${node.name}.ipv4', node.ipAddr)));
  final overlayMeshIps = await getOverlayMeshIps(workingDir, cluster);
  for (final entry in overlayMeshIps.entries) {
    substitutions['${entry.key}.overlayIp'] = entry.value;
  }

  // Add cache key for nix-store
  final trustedKeys = await getTrustedKeys(workingDir, secretsPwd);
  substitutions['nix-store.trusted-public-keys'] =
      "[ ${trustedKeys.map((k) => '"$k"').join(" ")} ]";

  final deployments = nodes.map((node) async {
    // Update configuration.nix by adding imported configuration file
    // for control plane services such as etcd.
    final authorizedKey = await publicKeyOf(workingDir, node);

    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);
    final sftp = await sshClient.sftp();

    await sftpSend(sftp, '${workingDir.path}/configuration.nix',
        '/etc/nixos/configuration.nix',
        substitutions: {
          'sshKey': authorizedKey,
          'nodeName': node.name,
          'nixVersion': nixVersion,
        });

    await sftpSend(sftp, '${workingDir.path}/flake.nix', '/etc/nixos/flake.nix',
        substitutions: {
          'nixVersion':
              nixVersion, // This is neither a secret or a node specific value, should probably not be a variable
          'nodeName': node.name,
          'hwArch':
              'x86_64-linux', // QUESTION: Should we read variables from target node?
        });

    await sftpSend(
        sftp, '${workingDir.path}/$nodeType', '/etc/nixos/cluster_node.nix',
        substitutions: {
          'etcdCluster': ctrlNodes
              .map(
                  (node) => '{ name = "${node.name}"; ip = "${node.ipAddr}"; }')
              .join(' '),
        });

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

  /// The names of the secrets that [nodeConfig] refers to, each once.
  final List<String> expectedSecrets;

  /// The names of the netrc secrets (also in [expectedSecrets]), each once.
  final List<String> expectedNetrcSecrets;

  /// The secret values by name. A secret that is missing locally is not
  /// here, but its name is in [expectedSecrets].
  final Map<String, String> secrets;
}

/// Prepares the deployment of the apps on [node] without contacting it.
///
/// Replaces the placeholders in `<configDir>/nodes/<name>.nix` with
/// [substitutions] and the `localhost.*` values of [node] (placeholders in
/// Nix comments are left alone), checks the names of the secrets it refers
/// to, and reads and decrypts those secrets, with [secretSubstitutions]
/// replaced in their values.
///
/// Throws [InvalidSecretName] (naming the file) for a `[%%secrets/<name>%%]`
/// placeholder with an invalid name, and the errors of
/// [loadSecretsForDeploy] for a secret that cannot be read.
Future<AppDeployment> prepareAppDeployment(
  Directory workingDir,
  ClusterNode node, {
  required Directory configDir,
  required String secretsPwd,
  required Map<String, String> substitutions,
  required Map<String, String> secretSubstitutions,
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
      expectedSecrets: expectedSecrets,
      expectedNetrcSecrets: expectedNetrcSecrets,
      skipNixComments: true,
    );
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
    expectedSecrets: expectedSecrets.toSet().toList(),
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
/// secrets, the netrc bootstrap, the app modules, its node configuration,
/// and last the removal of the secrets it no longer uses. The configuration
/// is written after the files it uses, so a deployment that fails part way
/// does not leave a configuration that refers to files that are not there.
Future<void> deployAppsOnNode(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
  Iterable<ClusterNode> nodes, {
  required String secretsPwd,
  bool debug = false,
  bool overlayNetwork = true,
  // If we are running a test, we add a test directory that contains separate node configurations
  Directory? testDir,
}) async {
  // Placeholders in secret values: the IP and overlay IP of each node.
  final clusterSubstitutions = Map.fromEntries(
      cluster.map((node) => MapEntry('${node.name}.ipv4', node.ipAddr)));

  if (overlayNetwork) {
    final overlayMeshIps = await getOverlayMeshIps(workingDir, cluster);
    for (final entry in overlayMeshIps.entries) {
      clusterSubstitutions['${entry.key}.overlayIp'] = entry.value;
    }
  }

  // Placeholders in node configurations: also the cache key for nix-store.
  final trustedKeys = await getTrustedKeys(workingDir, secretsPwd);
  final substitutions = {
    ...clusterSubstitutions,
    'nix-store.trusted-public-keys':
        "[ ${trustedKeys.map((k) => '"$k"').join(" ")} ]",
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
        secretSubstitutions: clusterSubstitutions,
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

      // Last, so the secrets of the previous configuration stay until the
      // new configuration is in place.
      await removeUnusedSecretsOnNode(sshClient, deployment.expectedSecrets);
    } finally {
      await closeSshQuietly(sshClient);
    }
  }));
}

Future<void> registerClusterNode(
  Directory workingDir,
  Iterable<ClusterNode> nodes, {
  required Iterable<ClusterNode> ctrlNodes,
  required List<String> services,
}) async {
  final registrations = nodes.map((node) async {
    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);

    final payload = {
      "name": node.name,
      "ipv4": node.ipAddr,
      "services": services
    };

    final jsonPayload = jsonEncode(payload).replaceAll('"', '\\"');
    try {
      await runOrThrow(sshClient, '''
      export ETCDCTL_DIAL_TIMEOUT=3s
      export ETCDCTL_CACERT=/root/certs/ca-chain.cert.pem
      export ETCDCTL_CERT=/root/certs/${node.name}-client-tls.cert.pem
      export ETCDCTL_KEY=/root/certs/${node.name}-client-tls.key.pem
      export ETCDCTL_API=3
      etcdctl --endpoints=https://${ctrlNodes.first.ipAddr}:2379 put /cluster/nodes/${node.name} "$jsonPayload"
    ''', nodeName: node.name, step: 'The registration with etcd');
    } finally {
      await closeSshQuietly(sshClient);
    }
    echo('Registered ${node.name} with etcd');
  });

  await Future.wait(registrations);
}

Future<void> unregisterClusterNode(
    Directory workingDir, Iterable<ClusterNode> nodes,
    {required Iterable<ClusterNode> ctrlNodes}) async {
  final registrations = nodes.map((node) async {
    final SSHSocket connection =
        await waitAndGetSshConnection(node, maxTries: 5);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);

    await sshClient.run('''
      export ETCDCTL_DIAL_TIMEOUT=3s
      export ETCDCTL_CACERT=/root/certs/ca-chain.cert.pem
      export ETCDCTL_CERT=/root/certs/\$(hostname)-client-tls.cert.pem
      export ETCDCTL_KEY=/root/certs/\$(hostname)-client-tls.key.pem
      export ETCDCTL_API=3
      etcdctl --endpoints=https://${ctrlNodes.first.ipAddr}:2379 del /cluster/nodes/\$(hostname)
      systemctl stop flannel
    ''');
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

    await sshClient.run('''
      systemctl restart confd
    ''');
    await closeSshQuietly(sshClient);
    echo('Regenerated confd templates for ${node.name}');
  });

  await Future.wait(triggers);
}
