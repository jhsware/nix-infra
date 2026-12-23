import 'dart:async';
import 'dart:io';
import 'package:dartssh2/dartssh2.dart';

import 'package:nix_infra/providers/providers.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/known_hosts.dart';
import 'package:nix_infra/nixos_infect.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/ssh_key_errors.dart';
import 'package:nix_infra/types.dart';

/// Create nodes using the provided infrastructure provider.
///
/// This function requires a provider that supports server creation.
/// For HetznerCloud, it also supports placement groups.
Future<List<String>> createNodes(
  Directory workingDir,
  List<String> nodeNames, {
  required InfrastructureProvider provider,
  required String location,
  required String sshKeyName,
  required String machineType,
  String? placementGroup,
}) async {
  if (provider.supportsAddSshKey) {
    await provider.addSshKeyToCloudProvider(workingDir, sshKeyName);
  }

  int? placementGroupId;
  if (placementGroup != null && provider.supportsPlacementGroups) {
    // Placement groups are HetznerCloud-specific
    if (provider is HetznerCloud) {
      final placementGroups = await provider.getPlacementGroups();
      if (placementGroups.any((el) => el.name == placementGroup)) {
        final group =
            placementGroups.firstWhere((el) => el.name == placementGroup);
        placementGroupId = group.id;
      } else {
        final group = await provider.createPlacementGroup(placementGroup);
        placementGroupId = group.id;
      }
    }
  }

  echo('************* SPAWNING NODES *************');
  //
  // 1. Find existing nodes by checking server list
  final existingNodes = (await provider.getServers()).toList();
  final createdNodes = <String>[];

  for (final name in nodeNames) {
    if (existingNodes.any((node) => node.name == name)) {
      echo('Node $name already exists, skipping!');
      continue;
    } else {
      echo("Node: $name doesn't exist, creating...");
      await provider.createServer(
        name,
        machineType,
        location,
        sshKeyName,
        placementGroupId,
      );
      createdNodes.add(name);
    }
  }
  return createdNodes;
}

/// Destroy nodes using the provided infrastructure provider.
///
/// This function requires a provider that supports server destruction. The
/// host key of a node is forgotten when the provider has destroyed it.
Future<void> destroyNodes(
  Directory workingDir,
  Iterable<ClusterNode> nodes, {
  required InfrastructureProvider provider,
}) async {
  if (!provider.supportsDestroyServer) {
    throw UnsupportedError(
      '${provider.providerName} does not support destroying servers. '
      'For self-hosted servers, remove them manually from servers.yaml instead.',
    );
  }

  echo('************* DESTROYING NODES *************');
  //
  // 1. Find existing nodes by checking server list
  final existingNodes = (await provider.getServers()).toList();

  final destroying = nodes.map((node) async {
    if (existingNodes.any((n) => n.name == node.name)) {
      echo('Node ${node.name} exists, destroying...');
      await provider.destroyServer(node.id);
      try {
        await forgetOldHostKeys(workingDir, [node]);
      } on HostKeyException catch (e) {
        // The node is gone, so this is not a failure of the command.
        echo('WARNING! The host key of ${node.name} was not forgotten. $e');
      }
    } else {
      echo('Node ${node.name} does not exist, skipping...');
    }
  });
  await Future.wait(destroying);
}

/// Forgets the host keys that are recorded for the addresses of [nodes], and
/// prints what was removed.
///
/// Only for servers that were just created or destroyed: a cloud provider
/// gives the address of a destroyed server to a new one. For any other
/// machine a changed key must stop the connection.
Future<void> forgetOldHostKeys(
    Directory workingDir, Iterable<ClusterNode> nodes) async {
  for (final node in nodes) {
    for (final key in await forgetHostKeys(workingDir, node)) {
      echo('Forgot the old host key of ${node.ipAddr} (${node.name}): '
          '${key.fingerprint} (${key.type})');
    }
  }
}

/// The script that installs NixOS on [node] with nixos-infect, and reboots
/// it when every step worked (not with [debug]).
///
/// [infect] is the version of nixos-infect, or a mutation of it.
/// [infectProvider] is the `PROVIDER` for nixos-infect.
///
/// The script downloads [infect] and the Nix installer and compares their
/// SHA-256 before it changes anything on the node. It stops before the reboot
/// when a step fails. A failed node is not rebooted and stays reachable over
/// SSH. Sentinels in the output:
/// - `NIX_INFRA_FACT <node>`: boot facts (EFI/BIOS, disks, efibootmgr)
/// - `NIX_INFRA_FAIL <node>`: a step failed, the node was not rebooted
/// - `NIX_INFRA_OK <node>`: all checks passed, reboot follows
String buildInstallScript(
  ClusterNode node, {
  required String nixVersion,
  InfectSource infect = InfectSource.pinned,
  String? infectProvider,
  bool debug = false,
}) {
  final muteUnlessDebug = debug ? '' : ' 2>/dev/null';
  final rebootCommand = debug
      ? "echo 'When --debug is set you are required to reboot the server manually.'"
      : 'reboot';
  final mutation = infect.mutation;
  final infectEnv = [
    if (infectProvider != null)
      'PROVIDER=${shellQuote(infectProvider, what: 'provider')}',
    r'NIX_INSTALL_URL="file://$INFECT_DIR/nix-install"',
    if (mutation == null)
      'NO_REBOOT=true'
    else
      // A mutation downloads nixos-infect itself, by default from a branch,
      // and does not check it. The commit of the mutation names its content.
      'NIXOS_INFECT_URL=${shellQuote(infectScriptUrl(infect.commit))}',
    r'NIX_CHANNEL="$CHANNEL"',
  ].join(' ');
  // Without /dev/null the script would read the rest of the install script,
  // which is the standard input of the shell.
  final installCommand = mutation == null
      ? '$infectEnv bash -x "\$INFECT_DIR/nixos-infect" </dev/null$muteUnlessDebug'
      : '$infectEnv bash "\$INFECT_DIR/nixos-infect" --apply </dev/null$muteUnlessDebug';

  return """#!/usr/bin/env bash
set -euo pipefail

NODE=${shellQuote(node.name, what: 'node name')}
CHANNEL=${shellQuote('nixos-$nixVersion', what: 'NixOS version')}

# Node boot facts, printed before muting so they are always visible
if [ -d /sys/firmware/efi ]; then echo "NIX_INFRA_FACT \$NODE: boot_mode=EFI"; else echo "NIX_INFRA_FACT \$NODE: boot_mode=BIOS"; fi
echo "NIX_INFRA_FACT \$NODE: disks=\$(lsblk -dno NAME,SIZE,TYPE 2>/dev/null | tr '\\n' ' ')"
if [ -d /sys/firmware/efi ] && command -v efibootmgr >/dev/null 2>&1; then
  efibootmgr 2>/dev/null | while IFS= read -r line; do
    printf 'NIX_INFRA_FACT %s: efi %s\\n' "\$NODE" "\$line"
  done || true
fi

# Nothing on the node is changed before both scripts are here and checked
${fetchCheckedFunction()}
INFECT_DIR=\$(mktemp -d) || { echo "NIX_INFRA_FAIL \$NODE: could not make a temporary folder"; exit 1; }
trap 'rm -rf "\$INFECT_DIR"' EXIT
reason=\$(fetch_checked nixos-infect ${shellQuote(infect.url)} ${infect.sha256} "\$INFECT_DIR/nixos-infect") || { echo "NIX_INFRA_FAIL \$NODE: \$reason"; exit 1; }
reason=\$(fetch_checked 'the Nix installer' ${shellQuote(nixInstallerUrl(pinnedNixInstallerVersion))} $pinnedNixInstallerSha256 "\$INFECT_DIR/nix-install") || { echo "NIX_INFRA_FAIL \$NODE: \$reason"; exit 1; }

echo "mute=on"
$installCommand || { echo "NIX_INFRA_FAIL \$NODE: nixos-infect exited with an error"; exit 1; }

# Make sure we use custom configuration on reboot
cp -f /root/configuration.nix /etc/nixos/configuration.nix || { echo "NIX_INFRA_FAIL \$NODE: could not install configuration.nix"; exit 1; }

test -x /nix/var/nix/profiles/system/bin/switch-to-configuration || { echo "NIX_INFRA_FAIL \$NODE: no NixOS system profile"; exit 1; }

# Some picks from the nixos-infect script
/nix/var/nix/profiles/system/sw/bin/nix-collect-garbage 2>/dev/null || true
# NIXOS_INSTALL_BOOTLOADER=1 forces a full bootloader install on every run.
# A retried install wipes the ESP, and without this flag install-grub skips
# grub-install because its state file is unchanged, which leaves the ESP
# without an EFI boot file.
NIXOS_INSTALL_BOOTLOADER=1 /nix/var/nix/profiles/system/bin/switch-to-configuration boot || { echo "NIX_INFRA_FAIL \$NODE: bootloader install failed"; exit 1; }

if [ -f /boot/grub/grub.cfg ]; then
  grep -q NixOS /boot/grub/grub.cfg || { echo "NIX_INFRA_FAIL \$NODE: no NixOS entry in /boot/grub/grub.cfg"; exit 1; }
else
  echo "NIX_INFRA_FACT \$NODE: no /boot/grub/grub.cfg, menu check skipped"
fi

if [ -d /sys/firmware/efi ]; then
  find /boot -maxdepth 4 -ipath '*/efi/boot/boot*.efi' 2>/dev/null | grep -q . || { echo "NIX_INFRA_FAIL \$NODE: no EFI boot file found under /boot"; exit 1; }
fi

echo "NIX_INFRA_OK \$NODE"
# Give the sentinel time to flush over SSH before the connection drops
sleep 2
$rebootCommand
""";
}

/// Installs NixOS on [nodes] with the script [infect], and reboots them.
///
/// Prints an error for a node where the install fails, and returns the names
/// of these nodes. When a script that was downloaded on a node is not the
/// expected one, throws an [InfectHashException] after the other nodes are
/// finished: do not retry.
Future<Set<String>> installNixos(
  Directory workingDir,
  Iterable<ClusterNode> nodes, {
  required String nixVersion,
  required String sshKeyName,
  InfectSource infect = InfectSource.pinned,
  InfrastructureProvider? provider,
  bool debug = true,
}) async {
  final progressBar = AsciiProgressBar();

  // nixos-infect no longer autodetects the provider (upstream elitak#226),
  // so we set PROVIDER explicitly, per node. servers.yaml is the source of
  // truth: a node with `provider: hetzner` gets PROVIDER=hetznercloud, a
  // static self-hosted node gets none. Nodes without cloud provider info
  // (external callers) default to hetznercloud unless they come from the
  // self-hosting provider. On Hetzner this enables doNetConf=y, which
  // generates the networking.nix that our configuration.nix imports.
  String? infectProvider(ClusterNode node) =>
      node.cloudProvider == 'hetzner' ||
              (node.cloudProvider == null &&
                  (provider == null || provider is HetznerCloud))
          ? 'hetznercloud'
          : null;

  final failedNodes = <String>{};
  final wrongHashNodes = <String>[];

  final installNixos = nodes.map((node) async {
    final progressBarId = <String, int?>{"current": null};
    final nodeOutput = StringBuffer();
// begore GC:
// NIXOS_CONFIG=/etc/nixos/configuration.nix nix-env --set -I nixpkgs=\$(realpath \$HOME/.nix-defexpr/channels/nixos) -f '<nixpkgs/nixos>' -p /nix/var/nix/profiles/system -A system;

    final installScript = buildInstallScript(node,
        nixVersion: nixVersion,
        infect: infect,
        infectProvider: infectProvider(node),
        debug: debug);
    final authorizedKey = await publicKeyOf(workingDir, node);

    final SSHSocket connection = await waitAndGetSshConnection(node);
    final SSHClient sshClient =
        await getSshClient(workingDir, node, connection);

    // await sshClient.run('mkdir -p /etc/nixos');

    final sftp = await sshClient.sftp();

    await sftpWrite(sftp, installScript, '/root/install.sh');

    await sftpSend(
        sftp, '${workingDir.path}/configuration.nix', '/root/configuration.nix',
        substitutions: {
          'nixVersion': nixVersion,
          // A new install. The first deploy writes this release to the
          // marker on the node (lib/node_facts.dart).
          'stateVersion': nixVersion,
          'nodeName': node.name,
          'sshKey': authorizedKey,
        });

    await closeSshQuietly(sshClient, sftp: sftp);

    try {
      bool mute = false;
      void onStdout(String str) {
        nodeOutput.write(str);
        // stdout.write('+');
        // return;

        if (str.contains('mute=on')) {
          mute = true;
        } else if (str.contains('mute=off')) {
          mute = false;
        }

        if (!debug && mute) {
          if (str.contains('NIX_INFRA_')) {
            // Sentinels and boot facts are always shown
            stdout.write('\n$str');
          } else if (str.contains('bin/nix-collect-garbage')) {
            // + /nix/var/nix/profiles/system/sw/bin/nix-collect-garbage
            progressBarId['current'] =
                progressBar.update(progressBarId['current'], 'GC');
          } else if (str.contains("renamed '/boot")) {
            // mv -v /boot /boot.bak
            progressBarId['current'] =
                progressBar.update(progressBarId['current'], '@');
          } else {
            // stdout.write('+');
            progressBarId['current'] =
                progressBar.update(progressBarId['current'], '+');
          }
        } else {
          stdout.write(str);
        }
      }

      // The shell of the node reads the script file. The exit status is not
      // checked: the reboot ends the connection, and the sentinels in the
      // output tell whether the install worked.
      await runSsh(workingDir, node, 'bash -s < /root/install.sh',
          onStdout: onStdout, onStderr: debug ? stderr.write : null);
      // Running in two part to allow nix-env to be provided by the profile script
    } on NodeKeyException catch (err) {
      // The key of the node is not available: say why.
      echo('ERROR! $err');
    } on UnsafeValueException catch (err) {
      echo('ERROR! $err');
    } on HostKeyException catch (err) {
      echo('ERROR! $err');
    } catch (err) {
      if (debug) echoDebug(err.toString());
    }

    final out = nodeOutput.toString();
    if (hasWrongHash(out)) wrongHashNodes.add(node.name);
    if (out.contains('NIX_INFRA_FAIL') || !out.contains('NIX_INFRA_OK')) {
      failedNodes.add(node.name);
      echo('ERROR! Install did not complete on ${node.name}. '
          'The node was not rebooted and is still reachable over SSH. '
          'Look for NIX_INFRA_FAIL in the output above.');
    }
  });

  await Future.wait(installNixos);

  final okNodes =
      nodes.where((node) => !failedNodes.contains(node.name)).toList();
  if (failedNodes.isNotEmpty) {
    echo('WARN! Install failed on: ${failedNodes.join(', ')}. '
        'These nodes were not rebooted and are still reachable over SSH.');
  }
  if (okNodes.isNotEmpty) await _rebuildAfterReboot(workingDir, okNodes);
  if (wrongHashNodes.isNotEmpty) throw InfectHashException(wrongHashNodes);
  return failedNodes;
}

/// Waits until [nodes] are back from the reboot into NixOS, and applies the
/// configuration.
Future<void> _rebuildAfterReboot(
    Directory workingDir, List<ClusterNode> nodes) async {
  await Future.delayed(const Duration(seconds: 5));

  await waitForSsh(nodes);

  final rebuildWaiters = nodes.map((node) async {
    try {
      await runSsh(
          workingDir, node, 'nixos-rebuild switch --fast 2>/dev/null',
          onStderr: stderr.write);
    } on HostKeyException catch (err) {
      // Such as a key that changed with the reboot into NixOS.
      echo('ERROR! $err');
    } catch (_) {}
  });

  await Future.wait(rebuildWaiters);
}

Future<void> rebootToNixos(Directory workingDir,
    ClusterConfiguration clusterConf, Iterable<ClusterNode> nodes) async {
  final bootToNixos = nodes.map((node) async {
    // debug(node.name);
    // The exit status is not checked: the reboot ends the connection.
    await runSsh(workingDir, node, 'reboot 2>/dev/null',
        onStdout: stdout.write, onStderr: stderr.write);
  });

  await Future.wait(bootToNixos);
}

/// Wait for servers to be ready after creation.
///
/// This is a HetznerCloud-specific operation that polls the server action status.
/// For other providers, this function does nothing (assumes servers are ready).
Future<void> waitForServers(
  Directory workingDir,
  Iterable<ClusterNode> nodes, {
  required InfrastructureProvider provider,
}) async {
  // Server action polling is HetznerCloud-specific
  if (provider is! HetznerCloud) {
    // For other providers, just wait for SSH to be available
    return;
  }

  final hcloud = provider;
  final waitForAll = nodes.map((node) async {
    var maxTries = 100;
    while (maxTries-- > 0) {
      final action = await hcloud.getServerAction(node, 'start_server');
      if (action['progress'] >= 100) return Future.value();

      await Future.delayed(const Duration(seconds: 2));
    }
  });

  await Future.wait(waitForAll);
}

Future<void> rebuildNixos(Directory workingDir,
    ClusterConfiguration clusterConf, Iterable<ClusterNode> nodes) async {
  final rebuild = nodes.map((node) async {
    // debug(node.name);
    // For debugging: nixos-rebuild switch --fast  --show-trace --option eval-cache false
    // The exit status is not checked: the connection can end.
    await runSsh(workingDir, node, 'nixos-rebuild switch --fast',
        onStdout: stdout.write, onStderr: stderr.write);
  });

  await Future.wait(rebuild);
}

/// The command that builds and activates the configuration in /etc/nixos.
///
/// With [reexec], nixos-rebuild first builds the nixos-rebuild of the new
/// configuration and continues with that one: for a change to another
/// release. Without it, the installed nixos-rebuild does the work.
///
/// `--fast` turns the re-exec off. Its newer name `--no-reexec` is refused by
/// the nixos-rebuild of 24.05, 24.11 and 25.05. `--fast` works from 24.05 up
/// to 26.11; from 25.11 on it prints a deprecation warning.
String nixosRebuildCommand({bool reexec = false}) =>
    'nixos-rebuild switch${reexec ? '' : ' --fast'} --impure';

/// Runs [nixosRebuildCommand] on all [nodes] in parallel and prints the
/// output of each node. [onSuccess] is called for each node where it
/// succeeded, also when it fails on another.
///
/// When every node has finished, throws one [Exception] that names each node
/// where `nixos-rebuild` failed and its exit status.
// Convert this to update nodes
Future<void> nixosRebuild(Directory workingDir, Iterable<ClusterNode> nodes,
    {void Function(ClusterNode node)? onSuccess}) async {
  final failed = await runOnNodes(nodes, (node) async {
    final result = await runCommandOverSshWithStatus(
        workingDir, node, nixosRebuildCommand());
    if (result.succeeded) onSuccess?.call(node);
    return result;
  });
  if (failed.isNotEmpty) {
    throw Exception('nixos-rebuild failed on ${failed.join(', ')}');
  }
}
