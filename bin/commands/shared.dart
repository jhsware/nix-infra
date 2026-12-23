import 'dart:io';
import 'package:args/command_runner.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:dotenv/dotenv.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/nixos_infect.dart';
import 'package:nix_infra/nixos_upgrade.dart';
import 'package:nix_infra/node_facts.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/ssh_key_map.dart';
import 'package:nix_infra/types.dart';
import 'package:nix_infra/providers/providers.dart';

import 'utils.dart';


/// Helper function to get the infrastructure provider.
///
/// Uses ProviderFactory.autoDetect to automatically choose between:
/// - SelfHosting if servers.yaml exists
/// - HetznerCloud if HCLOUD_TOKEN is set
///
/// When `SSH_KEY_MAP_PATH` is set in [env], the key map is read once here:
/// a key map that cannot be read, or has another version, stops the command
/// before any connection (the CLI may name the path). The provider reads it
/// again at each listing and uses the agent of `SSH_AUTH_SOCK` for the
/// machines that it names (docs/design/ssh_agent_keys.md §4).
Future<InfrastructureProvider> getProvider(
  Directory workingDir,
  DotEnv env,
  String sshKeyName,
) async {
  final keyMapPath = resolveSshKeyMapPath(env, workingDir);
  if (keyMapPath != null) checkSshKeyMap(keyMapPath);
  return await ProviderFactory.autoDetect(
    workingDir: workingDir,
    env: env,
    sshKeyName: sshKeyName,
    sshKeyMapPath: keyMapPath,
    sshAgentSocket: resolveSshAgentSocket(env),
  );
}

/// Reads the key map at [keyMapPath] once. Throws a readable Exception that
/// names the path when it cannot be read or does not follow the schema.
void checkSshKeyMap(String keyMapPath) {
  try {
    loadSshKeyMap(keyMapPath);
  } on SshKeyMapException catch (e) {
    throw Exception('${e.message} ($kSshKeyMapPathEnv: ${e.path})');
  }
}

/// Ends the command with exit code 1 when the remote command failed on a
/// node. [failed] is the result of [runOnNodes].
void _exitIfFailed(List<String> failed) {
  if (failed.isEmpty) return;
  echo('ERROR! Command failed on: ${failed.join(', ')}');
  exit(1);
}

class ProvisionCommand extends Command {
  @override
  final name = 'provision';
  @override
  final description = 'Provision new cluster nodes';

  ProvisionCommand() {
    argParser
      ..addFlag('batch', defaultsTo: false)
      ..addOption('node-names', mandatory: true)
      ..addOption('nixos-version')
      ..addOption('machine-type')
      ..addOption('location')
      ..addOption('placement-group')
      ..addOption('mutation',
          valueHelp: 'name',
          help: 'For development: install with a script from the folder '
              'mutations of nixos-infect. Needs --infect-commit and '
              '--infect-sha256')
      ..addOption('infect-commit',
          valueHelp: '40 hex characters',
          help: 'For development: use this commit of jhsware/nixos-infect '
              'instead of the one that this release pins')
      ..addOption('infect-sha256',
          valueHelp: '64 hex characters',
          help: 'The SHA-256 of the script at --infect-commit');
  }

  /// The script that installs NixOS, from the options.
  InfectSource _infectSource() {
    try {
      return InfectSource.fromOptions(
          commit: argResults!['infect-commit'],
          sha256: argResults!['infect-sha256'],
          mutation: argResults!['mutation']);
    } on FormatException catch (e) {
      usageException(e.message);
    }
  }

  @override
  void run() async {
    // First, so that a typing error does not leave a server behind.
    final infect = _infectSource();

    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final bool debug = (globalResults?['debug'] == true) ||
        (parent?.argResults?['debug'] == true);
    final sshKeyName =
        resolveSshKeyName(parent?.argResults, env, requireName: true);
    final List<String> nodeNames = argResults!['node-names'].split(' ');
    final String location = argResults!['location'];
    final String machineType = argResults!['machine-type'];
    final String? placementGroup = argResults!['placement-group'];
    final String nixOsVersion = argResults!['nixos-version'];

    final provider = await getProvider(workingDir, env, sshKeyName);

    final createdNodeNames = await createNodes(workingDir, nodeNames,
        provider: provider,
        sshKeyName: sshKeyName,
        location: location,
        machineType: machineType,
        placementGroup: placementGroup);

    Iterable<ClusterNode> provisioningServers;
    if (provider.supportsCreateServer) {
      provisioningServers = await provider.getServers(only: createdNodeNames);

      // Only new servers: an address can have the key of an earlier one.
      await forgetOldHostKeys(workingDir, provisioningServers);

      await waitForServers(
        workingDir,
        provisioningServers,
        provider: provider,
      );
    } else {
      // Machines of servers.yaml keep their recorded host key.
      provisioningServers = await provider.getServers(only: nodeNames);
    }

    await waitForSsh(provisioningServers);

    echo('Converting to NixOS... $nixOsVersion');
    echo('Using $infect');
    // Throws when a downloaded script is not the expected one: the retries
    // below would download the same file.
    await installNixos(
      workingDir,
      provisioningServers,
      nixVersion: nixOsVersion,
      sshKeyName: sshKeyName,
      debug: debug,
      infect: infect,
      provider: provider,
    );
    echo('Done!');

    // Early return because we need to manually reboot customised installs for now
    if (infect.mutation != null) {
      return;
    }

    // In debug mode the install script does not reboot the node, so the
    // NixOS check below would always see the old OS and retry the install.
    // A rerun of the install wipes the ESP, so retries must not happen here.
    // Instead we pause for a manual reboot and run the check once.
    if (debug) {
      final bool batch = argResults!['batch'];
      if (batch) {
        echo('NOTE: --debug is set. The nodes were NOT rebooted and the '
            'conversion check is skipped (--batch). Reboot the nodes '
            'manually, then rerun the remaining steps. Exiting with code 3 '
            'so chained scripts stop here.');
        exit(3);
      }
      echo('NOTE: --debug is set, the nodes were NOT rebooted.');
      stdout.write('Reboot the nodes manually now, then press Enter to run '
          'the conversion check (Ctrl+C to skip): ');
      stdin.readLineSync();
      await waitForSsh(provisioningServers);
      final notConverted = await getServersWithoutNixos(
          workingDir, provisioningServers,
          debug: true);
      if (notConverted.isNotEmpty) {
        echo('ERROR! Some nodes are still running the old OS: '
            '${notConverted.map((n) => n.name).join(', ')}');
        exit(2);
      }
      echo('All nodes are running NixOS.');
      return;
    }

    final allServers = await provider.getServers(only: nodeNames);
    int triesLeft = 3;
    List<ClusterNode> failedConversions =
        await getServersWithoutNixos(workingDir, allServers, debug: true);
    while (triesLeft-- > 0 && failedConversions.isNotEmpty) {
      echo('WARN! Some nodes are still running Ubuntu, retrying...');
      await installNixos(
        workingDir,
        failedConversions,
        nixVersion: nixOsVersion,
        sshKeyName: sshKeyName,
        debug: debug,
        infect: infect,
        provider: provider,
      );
      failedConversions = await getServersWithoutNixos(
          workingDir, provisioningServers,
          debug: true);
    }

    if (failedConversions.isNotEmpty) {
      echo('ERROR! Some nodes are still running Ubuntu');
      exit(2);
    }
  }
}

class GCCommand extends Command {
  @override
  final name = 'gc';
  @override
  final description = 'Garbage collect cluster node';

  GCCommand() {
    argParser
      ..addFlag('batch', defaultsTo: false)
      ..addOption('target', mandatory: true);
  }

  @override
  void run() async {
    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final bool batch = argResults!['batch'];
    final sshKeyName = resolveSshKeyName(parent?.argResults, env);
    final List<String> targets = argResults!['target'].split(' ');

    final provider = await getProvider(workingDir, env, sshKeyName);

    final nodes = await provider.getServers(only: targets);
    if (nodes.isEmpty) {
      echo('ERROR! Nodes not found in cluster: $targets');
      exit(2);
    }

    areYouSure(
        'This clears the rollback history. Are you sure you want to garbage collect?',
        batch);

    _exitIfFailed(await runOnNodes(
        nodes,
        (node) => runCommandOverSshWithStatus(
            workingDir, node, 'nix-collect-garbage -d')));
  }
}

/// `fleet upgrade-nixos` and `cluster upgrade-nixos`. The plan and the steps
/// are in lib/nixos_upgrade.dart.
class UpgradeNixOsCommand extends Command {
  @override
  final name = 'upgrade-nixos';
  @override
  final description = 'Upgrade NixOS on the nodes, one node at a time';

  UpgradeNixOsCommand() {
    argParser
      ..addFlag('batch', defaultsTo: false)
      ..addOption('nixos-version',
          mandatory: false,
          help: 'The NixOS release to change to, such as 26.05. Without it, '
              'the packages are updated within the release each node runs.')
      ..addFlag('allow-downgrade',
          defaultsTo: false,
          negatable: false,
          help: 'Allow a --nixos-version older than the release a node runs')
      ..addFlag('force',
          defaultsTo: false,
          negatable: false,
          help: 'Change the release also when configuration.nix or flake.nix '
              'on a node differs from the project')
      ..addOption('target', mandatory: true);
  }

  @override
  void run() async {
    final String? nixVersion = argResults!['nixos-version'];
    if (nixVersion != null && !isNixosRelease(nixVersion)) {
      usageException('Invalid --nixos-version "$nixVersion": expected a NixOS '
          'release such as 26.05.');
    }

    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final bool batch = argResults!['batch'];
    final bool allowDowngrade = argResults!['allow-downgrade'];
    final bool force = argResults!['force'];
    final sshKeyName = resolveSshKeyName(parent?.argResults, env);
    final List<String> targets = argResults!['target'].split(' ');

    final provider = await getProvider(workingDir, env, sshKeyName);

    // In the order of --target: the first node shows whether the upgrade works.
    final nodes = (await provider.getServers(only: targets)).toList()
      ..sort((a, b) =>
          targets.indexOf(a.name).compareTo(targets.indexOf(b.name)));
    if (nodes.isEmpty) {
      echo('ERROR! Nodes not found in cluster: $targets');
      exit(2);
    }

    // Every node is read and planned before one is changed.
    final upgrades = await Future.wait(nodes.map((node) async => NodeUpgrade(
        node, await readNodeFacts(workingDir, node),
        target: nixVersion, allowDowngrade: allowDowngrade)));
    echo('Upgrade plan:');
    for (final upgrade in upgrades) {
      echo('  $upgrade');
    }

    final refused = upgrades.where((u) => u.kind == UpgradeKind.refused);
    if (refused.isNotEmpty) {
      echo('ERROR! NixOS $nixVersion is older than the release these nodes '
          'run: ${refused.map((u) => u.node.name).join(', ')}. No node was '
          'changed. Pass --allow-downgrade to downgrade them.');
      exit(1);
    }

    areYouSure(
        nixVersion == null
            ? 'Update the packages on these nodes, each within the release it '
                'runs, one node at a time?'
            : 'Upgrade these nodes as planned above, one node at a time?',
        batch);

    final succeeded = await upgradeNodes(
        upgrades,
        (upgrade) => upgradeNode(
              upgrade,
              SshNodeAccess(workingDir, upgrade.node),
              render: (release) => renderBaseNixFiles(workingDir, upgrade.node,
                  nixVersion: release, facts: upgrade.facts),
              force: force,
            ));
    if (!succeeded) exit(1);
  }
}

class RollbackCommand extends Command {
  @override
  final name = 'rollback';
  @override
  final description = 'Rollback cluster node';

  RollbackCommand() {
    argParser
      ..addFlag('batch', defaultsTo: false)
      ..addOption('target', mandatory: true);
  }

  @override
  void run() async {
    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final bool batch = argResults!['batch'];
    final sshKeyName = resolveSshKeyName(parent?.argResults, env);
    final List<String> targets = argResults!['target'].split(' ');

    areYouSure('Are you sure you want to rollback?', batch);

    final provider = await getProvider(workingDir, env, sshKeyName);

    final nodes = await provider.getServers(only: targets);
    if (nodes.isEmpty) {
      echo('ERROR! Nodes not found in cluster: $targets');
      exit(2);
    }

    _exitIfFailed(await runOnNodes(
        nodes,
        (node) => runCommandOverSshWithStatus(
            workingDir, node, 'nixos-rebuild switch --rollback')));
  }
}

class SSHCommand extends Command {
  @override
  final name = 'ssh';
  @override
  final description = 'SSH into cluster node';

  SSHCommand() {
    argParser.addOption('target', mandatory: true);
  }

  @override
  void run() async {
    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final sshKeyName = resolveSshKeyName(parent?.argResults, env);
    final List<String> targets = argResults!['target'].split(' ');

    final provider = await getProvider(workingDir, env, sshKeyName);

    final name = argResults!['target'] as String;
    final nodes = await provider.getServers(only: targets);
    if (nodes.isEmpty) {
      echo('ERROR! Node not found in cluster: $name');
      exit(2);
    }
    final node = nodes.first;
    await openShellOverSsh(workingDir, node);
  }
}

class UploadCommand extends Command {
  @override
  final name = 'upload';
  @override
  final description = 'Send one or more files to target(s) over sftp.';

  UploadCommand() {
    argParser
      ..addOption('target', mandatory: true)
      ..addOption('file', mandatory: true)
      ..addOption('remote-path',
          defaultsTo: '/root/uploads',
          help: 'Remote destination path for uploaded files');
  }

  @override
  void run() async {
    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final sshKeyName = resolveSshKeyName(parent?.argResults, env);
    final List<String> targets = argResults!['target'].split(' ');
    final List<String> files = argResults!['file'].split(' ');

    final provider = await getProvider(workingDir, env, sshKeyName);

    final nodes = await provider.getServers(only: targets);
    if (nodes.isEmpty) {
      echo('ERROR! Node(s) not found in cluster: $targets');
      exit(2);
    }

    final String uploadPath = argResults!['remote-path'];

    final futs = nodes.map((node) async {
      echo('Connecting to ${node.name}...');
      final SSHSocket connection = await waitAndGetSshConnection(node);
      final SSHClient sshClient =
          await getSshClient(workingDir, node, connection);
      SftpClient? sftp;

      try {
        sftp = await sshClient.sftp();
        await sftpMkDirRecursive(sftp, uploadPath);

        final queue = [];
        for (final filePath in files) {
          FileSystemEntity entity = FileSystemEntity.typeSync(filePath) ==
                  FileSystemEntityType.directory
              ? Directory(filePath)
              : File(filePath);

          final relPath = entity.path.split("/").last;
          queue.add({
            "relPath": relPath,
            "entity": entity,
          });
        }

        while (queue.isNotEmpty) {
          final item = queue.removeAt(0);
          final entity = item["entity"];
          final relPath = item["relPath"];
          if (entity is Directory) {
            await sftpMkDir(sftp, '$uploadPath/$relPath');
            queue.addAll(entity.listSync().map((e) {
              final newRelPath = "$relPath/${e.path.split("/").last}";
              return {
                "relPath": newRelPath,
                "entity": e,
              };
            }));
            continue;
          }

          echoFromNode(node.name, 'Uploading $relPath');
          await sftpSend(sftp, entity.path, '$uploadPath/$relPath');
        }

        echoFromNode(node.name, 'Upload complete');
      } finally {
        await closeSshQuietly(sshClient, sftp: sftp);
      }
    });

    await Future.wait(futs);
  }
}

class CmdCommand extends Command {
  @override
  final name = 'cmd';
  @override
  final description = 'Run command on target machine(s)';

  CmdCommand() {
    argParser.addOption('target', mandatory: true);
  }

  @override
  void run() async {
    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final sshKeyName = resolveSshKeyName(parent?.argResults, env);
    final List<String> targets = argResults!['target'].split(' ');

    final provider = await getProvider(workingDir, env, sshKeyName);

    final nodes = await provider.getServers(only: targets);
    if (nodes.isEmpty) {
      echo('ERROR! Nodes not found in cluster: $targets');
      exit(2);
    }
    final cmd = argResults?.rest.join(' ') ?? 'uptime';

    _exitIfFailed(await runOnNodes(nodes,
        (node) => runCommandOverSshWithStatus(workingDir, node, cmd)));
  }
}

class ActionCommand extends Command {
  @override
  final name = 'action';
  @override
  final description = 'Run action on cluster node';
  bool overlayNetwork;

  ActionCommand({this.overlayNetwork = false}) {
    argParser
      ..addOption('target', mandatory: true)
      ..addOption('app-module', mandatory: true)
      ..addOption('cmd',
          mandatory: true,
          help: 'Arguments for action.sh, split into words as in a shell. Not '
              'for secrets')
      ..addOption('env-vars',
          mandatory: false,
          help: 'Environment variables for action.sh: <name>=<value>, '
              'separated by commas (a value cannot contain one). Not for '
              'secrets: programs on this computer can see them (ps), and '
              'they stay in the shell history')
      ..addOption('save-as-secret', mandatory: false)
      ..addFlag('batch',
          help: 'Run non-interactively using environment variables',
          defaultsTo: false);
  }

  @override
  void run() async {
    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final bool debug = (globalResults?['debug'] == true) ||
        (parent?.argResults?['debug'] == true);
    final bool batch = argResults!['batch'];
    final sshKeyName = resolveSshKeyName(parent?.argResults, env);
    final List<String> targets = argResults!['target'].split(' ');
    final String appModule = argResults?['app-module'];
    final String cmd = argResults?['cmd'];
    final String? secretNamespace = argResults?['save-as-secret'];
    final List<String> envVars = argResults?['env-vars']?.split(',') ?? [];

    final String secretsPwd = getSecretsPassword(env, batch,
        isNew: secretNamespace != null && isNewSecretsPassword(workingDir));

    final provider = await getProvider(workingDir, env, sshKeyName);

    final cluster = await provider.getServers();
    final nodes = await provider.getServers(only: targets);
    if (nodes.isEmpty) {
      echo('ERROR! Nodes not found in cluster: $targets');
      exit(2);
    }

    if (secretNamespace == null) {
      _exitIfFailed(await runOnNodes(
          nodes,
          (node) => runActionScriptOverSsh(
                workingDir,
                cluster,
                target: node,
                appModule: appModule,
                cmd: cmd,
                envVars: envVars,
                debug: debug,
                overlayNetwork: overlayNetwork,
              )));
    } else {
      if (nodes.length > 1) {
        echo('ERROR! Cannot save multiple secrets at once');
        exit(2);
      }
      // Refuse an existing name before the action runs on the node.
      final existsMessage =
          'ERROR! Secret "$secretNamespace" exists. Use --overwrite to replace it '
          '(nix-infra secrets store --overwrite).';
      if (secretExists(workingDir, secretNamespace)) {
        echo(existsMessage);
        exit(2);
      }
      final node = nodes.first;
      final result = await runActionScriptOverSsh(
        workingDir,
        cluster,
        target: node,
        appModule: appModule,
        cmd: cmd,
        envVars: envVars,
        overlayNetwork: overlayNetwork,
      );
      // The output is not printed: it may hold (a part of) the secret.
      if (!result.succeeded) {
        echo('ERROR! The action failed on ${node.name} (${result.exitText}); '
            'nothing was saved.');
        exit(1);
      }
      try {
        await saveSecret(
            workingDir, secretsPwd, secretNamespace, result.output);
      } on SecretExists {
        echo(existsMessage);
        exit(2);
      }
      echo('Output saved as secret: $secretNamespace');
    }
  }
}
