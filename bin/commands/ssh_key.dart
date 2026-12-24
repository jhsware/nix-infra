import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/known_hosts.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import './shared.dart';
import './utils.dart';


class SshKeyCommand extends Command {
  @override
  final name = 'ssh-key';
  @override
  final description =
      'Manage SSH keys for infrastructure access, and the host keys of machines';

  /// [recordHostPort] is a seam for the tests; nix-infra always uses 22.
  SshKeyCommand({int recordHostPort = 22}) {
    argParser
      ..addOption('working-dir',
          abbr: 'd', defaultsTo: '.', help: 'Directory to store SSH keys')
      ..addOption('env', help: 'Path to environment file');

    addSubcommand(CreateSshKeyCommand());
    addSubcommand(AddSshKeyCommand());
    addSubcommand(RemoveSshKeyCommand());
    addSubcommand(RecordHostCommand(port: recordHostPort));
    addSubcommand(ForgetHostCommand());
  }
}

class CreateSshKeyCommand extends Command {
  @override
  final name = 'create';
  @override
  final description = 'Create a new SSH key pair (Ed25519). The private key '
      'file has no passphrase.';

  CreateSshKeyCommand() {
    argParser
      ..addOption('name', help: 'SSH key name')
      ..addOption('email', help: 'SSH e-mail')
      ..addFlag('batch',
          defaultsTo: false, help: 'Has no effect: the command asks nothing');
  }

  @override
  void run() async {
    final workingDir = await getWorkingDirectory(parent?.argResults!['working-dir']);

    final String sshKeyName = argResults!['name'];
    final String sshEmail = argResults!['email'];

    await createSshKeyPair(
      workingDir,
      sshEmail,
      sshKeyName,
      debug: false,
    );
  }
}

class AddSshKeyCommand extends Command {
  @override
  final name = 'add';
  @override
  final description = 'Add an SSH public key to cloud provider. With '
      'SSH_KEY_MAP_PATH the public key of the "default" entry of the key map '
      'is added under --name.';

  AddSshKeyCommand() {
    argParser
      ..addOption('name', help: 'SSH key name')
      ..addFlag('batch', defaultsTo: false);
  }

  @override
  void run() async {
    final workingDir = await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final String? sshKeyName = argResults!['name'];
    if (sshKeyName == null || sshKeyName.isEmpty) {
      throw Exception('ssh-key add needs --name=<key name>: the name of the '
          'key at the cloud provider.');
    }

    final provider = await getProvider(workingDir, env, sshKeyName);
    await provider.addSshKeyToCloudProvider(workingDir, sshKeyName);
  }
}

class RemoveSshKeyCommand extends Command {
  @override
  final name = 'remove';
  @override
  final description = 'Remove an SSH public key from the cloud provider';

  RemoveSshKeyCommand() {
    argParser
      ..addOption('name', help: 'SSH key name')
      ..addFlag('batch',
          defaultsTo: false, help: 'Show the key, but do not ask');
  }

  @override
  void run() async {
    final workingDir = await getWorkingDirectory(parent?.argResults!['working-dir']);
    final env = await loadEnv(parent?.argResults!['env'], workingDir);

    final bool batch = argResults!['batch'];
    final String? sshKeyName = argResults!['name'];
    if (sshKeyName == null || sshKeyName.isEmpty) {
      throw Exception('ssh-key remove needs --name=<key name>: the name of '
          'the key at the cloud provider.');
    }

    final provider = await getProvider(workingDir, env, sshKeyName);

    // Another provider removes nothing, and says so.
    if (provider is HetznerCloud) {
      final fingerprint =
          await provider.fingerprintOfKeyToRemove(workingDir, sshKeyName);
      if (fingerprint != null) {
        echo('This SSH key will be removed from ${provider.providerName}:');
        areYouSure('Are you sure you want to remove this SSH key?', batch,
            affected: ['$sshKeyName $fingerprint']);
      }
    }
    await provider.removeSshKeyFromCloudProvider(workingDir, sshKeyName);
  }
}

/// The machines of --target of [command], a subcommand of `ssh-key`.
///
/// No SSH key is needed: these commands do not log in.
Future<(Directory, List<ClusterNode>)> _targetNodes(Command command) async {
  final workingDir =
      await getWorkingDirectory(command.parent?.argResults!['working-dir']);
  final env =
      await loadEnv(command.parent?.argResults!['env'], workingDir);
  final targets = (command.argResults!['target'] as String)
      .split(' ')
      .where((name) => name.isNotEmpty)
      .toList();

  final provider = await getProvider(workingDir, env, env['SSH_KEY'] ?? '');
  final nodes = (await provider.getServers(only: targets)).toList();
  if (nodes.isEmpty) {
    echo('ERROR! Nodes not found: $targets');
    exit(2);
  }
  return (workingDir, nodes);
}

String _describe(ClusterNode node, HostKeyInfo key) =>
    '${node.name} (${node.ipAddr}): ${key.type} ${key.fingerprint}';

class RecordHostCommand extends Command {
  @override
  final name = 'record-host';
  @override
  final description = 'Record the host key of machines in known_hosts of the '
      'project, and print its fingerprint. Compare it with the console of the '
      'provider. Does not log in.';

  /// [port] is a seam for the tests; nix-infra always uses 22.
  RecordHostCommand({this.port = 22}) {
    argParser.addOption('target',
        mandatory: true, help: 'Names of the machines, separated by spaces');
  }

  final int port;

  @override
  Future<void> run() async {
    final (workingDir, nodes) = await _targetNodes(this);
    final failed = <String>[];
    for (final node in nodes) {
      try {
        final (:key, :added) = await recordHostKey(workingDir, node,
            await fetchHostKey(workingDir, node, port: port),
            port: port);
        echo('${_describe(node, key)} '
            '${added ? '[recorded]' : '[was recorded already]'}');
      } on Exception catch (e) {
        // The other machines are still recorded.
        failed.add(node.name);
        echo('ERROR! ${'$e'.replaceFirst('Exception: ', '')}');
      }
    }
    if (failed.isNotEmpty) {
      throw Exception('No host key was recorded for ${failed.join(', ')}');
    }
  }
}

class ForgetHostCommand extends Command {
  @override
  final name = 'forget-host';
  @override
  final description = 'Forget the recorded host key of machines, such as after '
      'a new installation. The next connection records the new key.';

  ForgetHostCommand() {
    argParser.addOption('target',
        mandatory: true, help: 'Names of the machines, separated by spaces');
  }

  @override
  Future<void> run() async {
    final (workingDir, nodes) = await _targetNodes(this);
    for (final node in nodes) {
      final keys = await forgetHostKeys(workingDir, node);
      for (final key in keys) {
        echo('${_describe(node, key)} [forgotten]');
      }
      if (keys.isEmpty) {
        echo('${node.name} (${node.ipAddr}): no host key is recorded');
      }
    }
  }
}
