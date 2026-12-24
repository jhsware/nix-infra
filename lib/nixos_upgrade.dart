// The upgrade of NixOS on the nodes (`fleet upgrade-nixos` and
// `cluster upgrade-nixos`): the plan, the steps on one node, and the check
// afterwards. See docs/FLEET.md "Upgrade NixOS".
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/node_facts.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';

/// What `upgrade-nixos` does on a node.
enum UpgradeKind {
  /// Update nixpkgs within the release the node runs.
  packageUpdate,

  /// Change to a newer release.
  majorUpgrade,

  /// Change to an older release; the same steps as [majorUpgrade].
  downgrade,

  /// The target is an older release and downgrades are not allowed.
  refused,
}

/// The [UpgradeKind] for a node that runs the release [running]. Without a
/// [target] the node keeps its release.
UpgradeKind upgradeKind(String running, String? target,
    {bool allowDowngrade = false}) {
  final order = target == null ? 0 : compareNixosReleases(target, running);
  if (order == 0) return UpgradeKind.packageUpdate;
  if (order > 0) return UpgradeKind.majorUpgrade;
  return allowDowngrade ? UpgradeKind.downgrade : UpgradeKind.refused;
}

/// The planned upgrade of one node.
class NodeUpgrade {
  /// Plans the upgrade of [node] to the release [target], or within the
  /// release it runs when [target] is null.
  NodeUpgrade(this.node, this.facts,
      {String? target, bool allowDowngrade = false})
      : target = target ?? facts.runningVersion,
        kind = upgradeKind(facts.runningVersion, target,
            allowDowngrade: allowDowngrade);

  final ClusterNode node;

  /// The facts of the node before the upgrade.
  final NodeFacts facts;

  /// The release the node runs after the upgrade.
  final String target;

  final UpgradeKind kind;

  /// The line of the printed plan.
  @override
  String toString() {
    final running = facts.runningVersion;
    return switch (kind) {
      UpgradeKind.packageUpdate =>
        '${node.name}: $running (update packages within $running)',
      UpgradeKind.majorUpgrade =>
        '${node.name}: $running -> $target (major upgrade)',
      UpgradeKind.downgrade => '${node.name}: $running -> $target (downgrade)',
      UpgradeKind.refused =>
        '${node.name}: $running -> $target (refused: older release)',
    };
  }
}

/// The commands that upgrade a node, in order, each with the name of its step.
///
/// nixos-rebuild builds from /etc/nixos/flake.nix when that file exists, also
/// without `--flake`, so the nixpkgs in /etc/nixos/flake.lock is what an
/// upgrade must change. Only that input is updated. The channel does not
/// change the build; it keeps `<nixpkgs>` (`nix-shell`) on the node current.
List<(String step, String command)> upgradeCommands(NodeUpgrade upgrade) {
  final changesRelease = upgrade.kind != UpgradeKind.packageUpdate;
  const updateLock = (
    'nix flake update',
    'nix flake update nixpkgs --flake /etc/nixos',
  );
  const updateChannel = ('nix-channel --update', 'nix-channel --update');
  return [
    if (changesRelease) ...[
      (
        'nix-channel --add',
        shellCommand([
          'nix-channel',
          '--add',
          'https://nixos.org/channels/nixos-${upgrade.target}',
          'nixos',
        ]),
      ),
      updateChannel,
      updateLock,
    ] else ...[
      updateLock,
      updateChannel,
    ],
    ('nixos-rebuild', nixosRebuildCommand(reexec: changesRelease)),
  ];
}

/// The paths of [expected] (text by remote path) whose text in [onNode] is
/// different or missing. Only the kind of line ending (`\r\n` or `\n`) is
/// ignored.
List<String> changedFiles(
    Map<String, String> expected, Map<String, String?> onNode) {
  String? normalized(String? text) => text?.replaceAll('\r\n', '\n');
  return [
    for (final MapEntry(key: path, value: text) in expected.entries)
      if (normalized(onNode[path]) != normalized(text)) path,
  ];
}

const _versionLabel = 'nixos-version: ';
const _stateVersionLabel = 'state-version: ';
const _bootedKernelLabel = 'booted kernel: ';
const _currentKernelLabel = 'current kernel: ';

/// The script that reads the state of a node after an upgrade, for
/// [checkUpgrade]. It changes nothing, and fails when a value cannot be read.
///
/// The values have labels, because the output also holds what the shell
/// writes to stderr.
const upgradeCheckScript = '''
set -e
version=\$(nixos-version)
echo "$_versionLabel\$version"
state=\$(cat $stateVersionMarker)
echo "$_stateVersionLabel\$state"
echo "$_bootedKernelLabel\$(readlink /run/booted-system/kernel || true)"
echo "$_currentKernelLabel\$(readlink /run/current-system/kernel || true)"
systemctl --failed --no-legend --plain
''';

/// What [checkUpgrade] found.
class UpgradeCheck {
  const UpgradeCheck(
      {this.errors = const [],
      this.failedUnits = const [],
      this.rebootNeeded = false});

  /// Why the upgrade counts as failed; empty when it succeeded.
  final List<String> errors;

  /// The failed systemd units. They do not fail the upgrade.
  final List<String> failedUnits;

  /// Whether the node runs another kernel than the one of the new system.
  final bool rebootNeeded;
}

/// Checks [output], what [upgradeCheckScript] printed after an upgrade to the
/// release [target]. [stateVersion] is the marker before the upgrade.
UpgradeCheck checkUpgrade(String output,
    {required String target, required String stateVersion}) {
  final lines = const LineSplitter().convert(output);
  String valueOf(String label) => lines
      .firstWhere((line) => line.startsWith(label), orElse: () => label)
      .substring(label.length)
      .trim();

  final version = valueOf(_versionLabel);
  String? release;
  try {
    release = majorNixosVersion(version);
  } on FormatException {
    // Not a release: reported below with the text that was found.
  }
  final foundStateVersion = valueOf(_stateVersionLabel);
  final bootedKernel = valueOf(_bootedKernelLabel);
  final currentKernel = valueOf(_currentKernelLabel);

  return UpgradeCheck(
    errors: [
      if (release != target)
        'expected NixOS $target, found ${version.isEmpty ? 'none' : version}',
      if (foundStateVersion != stateVersion)
        '$stateVersionMarker changed from "$stateVersion" to '
            '"$foundStateVersion"',
    ],
    failedUnits: [
      // UNIT LOAD ACTIVE SUB DESCRIPTION
      for (final columns in lines.map((l) => l.trim().split(RegExp(r'\s+'))))
        if (columns.length >= 4 && columns[2] == 'failed') columns[0],
    ],
    rebootNeeded: bootedKernel.isNotEmpty &&
        currentKernel.isNotEmpty &&
        bootedKernel != currentKernel,
  );
}

/// How [upgradeNode] reaches a node; [SshNodeAccess], or a fake in a test.
abstract interface class NodeAccess {
  /// Runs [command]. A command that fails does not throw. With [waitForSsh],
  /// waits first until the SSH port answers.
  Future<SshCommandResult> run(String command, {bool waitForSsh = false});

  /// The text of each of [paths]; null for a file that does not exist.
  Future<Map<String, String?>> readFiles(Iterable<String> paths);

  /// Writes [files], the text of each file by its path.
  Future<void> writeFiles(Map<String, String> files);
}

/// [NodeAccess] over SSH and SFTP.
class SshNodeAccess implements NodeAccess {
  /// [port] is a seam for the tests against a local `sshd`; nix-infra always
  /// uses 22.
  const SshNodeAccess(this.workingDir, this.node, {this.port = 22});

  final Directory workingDir;
  final ClusterNode node;
  final int port;

  @override
  Future<SshCommandResult> run(String command,
      {bool waitForSsh = false}) async {
    if (waitForSsh) {
      (await waitAndGetSshConnection(node, port: port)).destroy();
    }
    return runCommandOverSshWithStatus(workingDir, node, command, port: port);
  }

  @override
  Future<Map<String, String?>> readFiles(Iterable<String> paths) =>
      _withSftp((sftp) async =>
          {for (final path in paths) path: await sftpReadString(sftp, path)});

  @override
  Future<void> writeFiles(Map<String, String> files) =>
      _withSftp((sftp) => sftpWriteAll(sftp, files));

  Future<T> _withSftp<T>(Future<T> Function(SftpClient sftp) body) async {
    final connection = await waitAndGetSshConnection(node, port: port);
    final sshClient =
        await getSshClient(workingDir, node, connection, port: port);
    SftpClient? sftp;
    try {
      sftp = await sshClient.sftp();
      return await body(sftp);
    } finally {
      await closeSshQuietly(sshClient, sftp: sftp);
    }
  }
}

/// The step of [upgradeNode] that failed, and how.
class UpgradeFailure {
  const UpgradeFailure(this.step, [this.reason]);

  final String step;

  /// The exit status of the command of the step ([SshCommandResult.exitText])
  /// or `error`. Null when the step ran no command that failed; the reason is
  /// then already printed.
  final String? reason;

  @override
  String toString() => reason == null ? step : '$step, $reason';
}

/// Upgrades one node and checks the result. Prints the output of every step.
/// Returns the step that failed, after which nothing more was done, or null.
///
/// For a change of the release, the base NixOS files are replaced first.
/// [render] gives them for a release (`renderBaseNixFiles`). They must be on
/// the node as a deploy of its current release writes them, unless [force] is
/// set: otherwise edits that were never deployed would go out together with
/// the older modules of the node.
Future<UpgradeFailure?> upgradeNode(
  NodeUpgrade upgrade,
  NodeAccess access, {
  required Future<Map<String, String>> Function(String release) render,
  bool force = false,
}) async {
  if (upgrade.kind == UpgradeKind.refused) {
    throw ArgumentError.value(upgrade, 'upgrade', 'is refused');
  }
  final name = upgrade.node.name;
  var step = '';
  try {
    if (upgrade.kind != UpgradeKind.packageUpdate) {
      if (!force) {
        step = 'check for undeployed changes';
        final expected = await render(upgrade.facts.runningVersion);
        final changed =
            changedFiles(expected, await access.readFiles(expected.keys));
        for (final path in changed) {
          echo('ERROR! $name: $path differs from the project. Deploy the '
              'project first (nix-infra fleet update / cluster update-node) '
              'or pass --force.');
        }
        if (changed.isNotEmpty) return UpgradeFailure(step);
      }
      step = 'write the configuration';
      await access.writeFiles(await render(upgrade.target));
    }

    for (final (commandStep, command) in upgradeCommands(upgrade)) {
      step = commandStep;
      echoFromNode(name, '> $command');
      final result = await access.run(command);
      echoFromNode(name, result.output);
      if (!result.succeeded) return UpgradeFailure(step, result.exitText);
    }

    step = 'verify';
    // The new configuration may have restarted sshd or the network.
    final result = await access.run(upgradeCheckScript, waitForSsh: true);
    echoFromNode(name, result.output);
    if (!result.succeeded) return UpgradeFailure(step, result.exitText);
    final check = checkUpgrade(result.output,
        target: upgrade.target, stateVersion: upgrade.facts.stateVersion);
    if (check.failedUnits.isNotEmpty) {
      echo('WARNING! $name: failed units: ${check.failedUnits.join(', ')}');
    }
    if (check.rebootNeeded) {
      echo('$name: reboot needed to use the new kernel');
    }
    for (final error in check.errors) {
      echo('ERROR! $name: $error');
    }
    return check.errors.isEmpty ? null : UpgradeFailure(step);
  } catch (error) {
    // Such as a lost connection, or a template that cannot be read. Returned
    // as a failure, so that the summary of upgradeNodes is still printed.
    echo('ERROR! $name: ${'$error'.replaceFirst('Exception: ', '')}');
    return UpgradeFailure(step, 'error');
  }
}

/// Runs [run] ([upgradeNode]) for [upgrades], one node at a time, and stops at
/// the first failure. Prints which nodes were upgraded, which one failed and
/// which were not started. Returns whether every node was upgraded.
Future<bool> upgradeNodes(List<NodeUpgrade> upgrades,
    Future<UpgradeFailure?> Function(NodeUpgrade upgrade) run) async {
  String namesOf(Iterable<NodeUpgrade> some) =>
      some.isEmpty ? 'none' : some.map((u) => u.node.name).join(', ');

  for (final (index, upgrade) in upgrades.indexed) {
    final failure = await run(upgrade);
    if (failure != null) {
      echo('Upgraded: ${namesOf(upgrades.take(index))}');
      echo('Failed: ${upgrade.node.name} ($failure)');
      echo('Not started: ${namesOf(upgrades.skip(index + 1))}');
      return false;
    }
  }
  echo('Upgraded: ${namesOf(upgrades)}');
  return true;
}
