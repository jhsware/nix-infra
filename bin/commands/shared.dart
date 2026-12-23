import 'dart:io';
import 'package:args/command_runner.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:dotenv/dotenv.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/ssh_identity.dart';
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
      ..addOption('mutation');
  }

  @override
  void run() async {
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
    final String? mutation = argResults!['mutation'];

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

      await clearKnownHosts(provisioningServers);

      await waitForServers(
        workingDir,
        provisioningServers,
        provider: provider,
      );
    } else {
      provisioningServers = await provider.getServers(only: nodeNames);

      await clearKnownHosts(provisioningServers);
    }

    await waitForSsh(provisioningServers);

    echo('Converting to NixOS... $nixOsVersion');
    await installNixos(
      workingDir,
      provisioningServers,
      nixVersion: nixOsVersion,
      sshKeyName: sshKeyName,
      debug: debug,
      mutation: mutation,
      provider: provider,
    );
    echo('Done!');

    // Early return because we need to manually reboot customised installs for now
    if (mutation != null) {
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

class UpgradeNixOsCommand extends Command {
  @override
  final name = 'upgrade-nixos';
  @override
  final description = 'Upgrade cluster node';

  UpgradeNixOsCommand() {
    argParser
      ..addFlag('batch', defaultsTo: false)
      ..addOption('nixos-version', mandatory: false)
      ..addOption('target', mandatory: true);
  }

  @override
  void run() async {
    final workingDir =
        await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final bool batch = argResults!['batch'];
    final String? nixVersion = argResults!['nixos-version'];
    final sshKeyName = resolveSshKeyName(parent?.argResults, env);
    final List<String> targets = argResults!['target'].split(' ');

    areYouSure('Are you sure you want to upgrade to NixOS $nixVersion?', batch);

    final provider = await getProvider(workingDir, env, sshKeyName);

    final nodes = await provider.getServers(only: targets);
    if (nodes.isEmpty) {
      echo('ERROR! Nodes not found in cluster: $targets');
      exit(2);
    }

    await Future.wait(nodes.map((node) async {
      String outp;

      outp = await runCommandOverSsh(workingDir, node, 'nixos-version');
      echoFromNode(node.name, 'Current NixOS version: $outp');

      // If we do a major upgrade we need to perform some extra steps
      if (nixVersion != null && !outp.startsWith(nixVersion)) {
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

        await sftpSend(
            sftp, '${workingDir.path}/flake.nix', '/etc/nixos/flake.nix',
            substitutions: {
              'nixVersion':
                  nixVersion, // This is neither a secret or a node specific value, should probably not be a variable
              'nodeName': node.name,
              'hwArch':
                  'x86_64-linux', // QUESTION: Should we read variables from target node?
            });

        await closeSshQuietly(sshClient, sftp: sftp);

        outp = await runCommandOverSsh(workingDir, node,
            'nix-channel --add https://nixos.org/channels/nixos-$nixVersion nixos');
        echoFromNode(node.name, outp);
      }

      // Now perform the actual update
      outp = await runCommandOverSsh(workingDir, node, 'nix-channel --update');
      echoFromNode(node.name, outp);

      outp = await runCommandOverSsh(
          workingDir, node, 'nixos-rebuild switch --fast');
      echoFromNode(node.name, outp);

      outp = await runCommandOverSsh(workingDir, node, 'nixos-version');
      echoFromNode(node.name, 'Upgraded NixOS version: $outp');
    }));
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
      ..addOption('cmd', mandatory: true)
      ..addOption('env-vars', mandatory: false)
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

    final String secretsPwd = getSecretsPassword(env, batch);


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
