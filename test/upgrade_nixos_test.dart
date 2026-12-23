// `upgrade-nixos` (lib/nixos_upgrade.dart): the version rules, the plan, the
// steps on a node, and the check afterwards. The steps run against a fake
// node; no NixOS is needed. SshNodeAccess runs against a local `sshd`, and is
// skipped when `ssh-keygen` or `sshd` cannot be found.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:nix_infra/nixos_upgrade.dart';
import 'package:nix_infra/node_facts.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

const configurationPath = '/etc/nixos/configuration.nix';
const flakePath = '/etc/nixos/flake.nix';

const updateLock = 'nix flake update nixpkgs --flake /etc/nixos';
const updateChannel = 'nix-channel --update';
const addChannel = "'nix-channel' '--add' "
    "'https://nixos.org/channels/nixos-26.11' 'nixos'";

NodeUpgrade plan(String name, String running,
        {String? target, bool allowDowngrade = false}) =>
    NodeUpgrade(
        ClusterNode(name, '127.0.0.1', 1, 'test-key'),
        NodeFacts(
            hwArch: 'x86_64-linux',
            runningVersion: running,
            stateVersion: '25.05'),
        target: target,
        allowDowngrade: allowDowngrade);

/// The output of [upgradeCheckScript].
String checkOutput({
  String version = '26.05.20260630.b6018f8 (Yarara)',
  String stateVersion = '25.05',
  String bootedKernel = '/nix/store/a-linux-6.12/bzImage',
  String currentKernel = '/nix/store/a-linux-6.12/bzImage',
  String units = '',
}) =>
    'nixos-version: $version\n'
    'state-version: $stateVersion\n'
    'booted kernel: $bootedKernel\n'
    'current kernel: $currentKernel\n'
    '$units';

Future<Map<String, String>> render(String release) async => {
      configurationPath: 'configuration for $release\n',
      flakePath: 'flake for $release\n',
    };

/// A node that records what is done to it.
class FakeNode implements NodeAccess {
  FakeNode({Map<String, String>? files, this.results = const {}, String? check})
      : files = {...?files},
        check = check ?? checkOutput();

  final Map<String, String> files;

  /// The result of a command; exit status 0 for one that is not here.
  final Map<String, SshCommandResult> results;

  /// The output of [upgradeCheckScript].
  final String check;

  /// The commands and file accesses, in order.
  final log = <String>[];

  @override
  Future<SshCommandResult> run(String command,
      {bool waitForSsh = false}) async {
    if (command == upgradeCheckScript) {
      log.add(waitForSsh ? 'wait, check' : 'check');
      return results[command] ?? SshCommandResult(check, 0);
    }
    log.add(command);
    return results[command] ?? const SshCommandResult('', 0);
  }

  @override
  Future<Map<String, String?>> readFiles(Iterable<String> paths) async {
    log.add('read');
    return {for (final p in paths) p: files[p]};
  }

  @override
  Future<void> writeFiles(Map<String, String> newFiles) async {
    log.add('write');
    files.addAll(newFiles);
  }
}

/// Runs [body] and returns its result and what it printed.
Future<(T, String)> capture<T>(Future<T> Function() body) async {
  final printed = <String>[];
  final result = await runZoned(body,
      zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line)));
  return (result, printed.join('\n'));
}

void main() {
  test('isNixosRelease', () {
    for (final version in ['26.05', '25.11']) {
      expect(isNixosRelease(version), isTrue, reason: version);
    }
    for (final version in ['26.5', '2026.05', '26.05.1', '', '26.05\n']) {
      expect(isNixosRelease(version), isFalse, reason: '"$version"');
    }
  });

  test('compareNixosReleases: the year first, then the month', () {
    expect(compareNixosReleases('25.11', '26.05'), isNegative);
    expect(compareNixosReleases('26.05', '26.11'), isNegative);
    expect(compareNixosReleases('26.11', '25.11'), isPositive);
    expect(compareNixosReleases('26.05', '26.05'), 0);
  });

  test('nixosRebuildCommand', () {
    expect(nixosRebuildCommand(), 'nixos-rebuild switch --fast --impure');
    expect(nixosRebuildCommand(reexec: true), 'nixos-rebuild switch --impure');
  });

  group('the plan', () {
    test('without a target every node keeps its release', () {
      for (final running in ['25.11', '26.05']) {
        final upgrade = plan('n', running);
        expect(upgrade.kind, UpgradeKind.packageUpdate);
        expect(upgrade.target, running);
        expect('$upgrade', 'n: $running (update packages within $running)');
      }
    });

    test('the same release', () {
      expect(plan('n', '26.05', target: '26.05').kind,
          UpgradeKind.packageUpdate);
    });

    test('a newer release', () {
      final upgrade = plan('n', '26.05', target: '26.11');
      expect(upgrade.kind, UpgradeKind.majorUpgrade);
      expect('$upgrade', 'n: 26.05 -> 26.11 (major upgrade)');
    });

    test('an older release is refused, unless downgrades are allowed', () {
      final refused = plan('n', '26.11', target: '26.05');
      expect(refused.kind, UpgradeKind.refused);
      expect('$refused', 'n: 26.11 -> 26.05 (refused: older release)');

      final downgrade =
          plan('n', '26.11', target: '26.05', allowDowngrade: true);
      expect(downgrade.kind, UpgradeKind.downgrade);
      expect('$downgrade', 'n: 26.11 -> 26.05 (downgrade)');
    });
  });

  test('changedFiles ignores the kind of line ending and nothing else', () {
    const expected = {'a': 'one\ntwo\n'};
    expect(changedFiles(expected, {'a': 'one\ntwo\n'}), isEmpty);
    expect(changedFiles(expected, {'a': 'one\r\ntwo\r\n'}), isEmpty);
    expect(changedFiles({'a': 'one\r\n'}, {'a': 'one\n'}), isEmpty);
    for (final other in ['one\ntwo', 'one\ntwo \n', 'one\n\ntwo\n', '', null]) {
      expect(changedFiles(expected, {'a': other}), ['a'], reason: '"$other"');
    }
  });

  group('checkUpgrade', () {
    UpgradeCheck check(String output) =>
        checkUpgrade(output, target: '26.05', stateVersion: '25.05');

    test('a node as expected', () {
      final result = check(checkOutput());
      expect(result.errors, isEmpty);
      expect(result.failedUnits, isEmpty);
      expect(result.rebootNeeded, isFalse);
    });

    test('another release, or none', () {
      expect(check(checkOutput(version: '25.11.1.a (Xantusia)')).errors,
          ['expected NixOS 26.05, found 25.11.1.a (Xantusia)']);
      expect(check('').errors.first, 'expected NixOS 26.05, found none');
    });

    test('a changed marker is an error that names the file', () {
      expect(check(checkOutput(stateVersion: '26.05')).errors,
          ['$stateVersionMarker changed from "25.05" to "26.05"']);
    });

    test('failed units and another kernel are not errors', () {
      final result = check('bash: warning: setlocale: cannot change locale\n'
          '${checkOutput(
        currentKernel: '/nix/store/b-linux-6.18/bzImage',
        units: 'nginx.service loaded failed failed Nginx Web Server\n'
            'a.timer       loaded failed failed A timer\n',
      )}');
      expect(result.errors, isEmpty);
      expect(result.failedUnits, ['nginx.service', 'a.timer']);
      expect(result.rebootNeeded, isTrue);
    });

    test('no reboot notice when a kernel is not known', () {
      expect(check(checkOutput(bootedKernel: '')).rebootNeeded, isFalse);
    });

    // The script in a real shell, with fakes of the tools on PATH and the
    // marker in a temporary folder.
    group('with the output of upgradeCheckScript', () {
      late Directory dir;

      setUp(() => dir = Directory.systemTemp.createTempSync('nix_infra_chk_'));
      tearDown(() => dir.deleteSync(recursive: true));

      ProcessResult run({required String nixosVersion}) {
        final marker = File(path.join(dir.path, 'state-version'))
          ..writeAsStringSync('25.05\n');
        for (final (name, body) in [
          ('nixos-version', nixosVersion),
          ('readlink', r'echo "/nix/store$1"'),
          ('systemctl', 'echo "a.service loaded failed failed A"'),
        ]) {
          final file = File(path.join(dir.path, 'bin', name))
            ..createSync(recursive: true)
            ..writeAsStringSync('#!/bin/sh\n$body\n');
          expect(Process.runSync('chmod', ['700', file.path]).exitCode, 0);
        }
        return Process.runSync('bash', [
          '-c',
          upgradeCheckScript.replaceAll(stateVersionMarker, marker.path),
        ], environment: {
          'PATH':
              '${path.join(dir.path, 'bin')}:${Platform.environment['PATH']}',
        });
      }

      test('every value is read', () {
        final output = run(nixosVersion: 'echo "26.05.1.a (Yarara)"');
        expect(output.exitCode, 0, reason: '${output.stderr}');
        final result = check('${output.stdout}');
        expect(result.errors, isEmpty);
        expect(result.failedUnits, ['a.service']);
        expect(result.rebootNeeded, isTrue);
      });

      test('it fails when nixos-version fails', () {
        expect(run(nixosVersion: 'exit 7').exitCode, 7);
      });
    });
  });

  group('upgradeNode', () {
    test('within a release: the lock, the channel, the rebuild, the check',
        () async {
      final node = FakeNode();
      final (failure, _) = await capture(
          () => upgradeNode(plan('n', '26.05'), node, render: render));
      expect(failure, isNull);
      expect(node.log, [
        updateLock,
        updateChannel,
        'nixos-rebuild switch --fast --impure',
        'wait, check',
      ]);
    });

    test('to a newer release: the files of the target, then the commands',
        () async {
      final node = FakeNode(
          files: await render('26.05'),
          check: checkOutput(version: '26.11.1.a (Z)'));
      final (failure, _) = await capture(() => upgradeNode(
          plan('n', '26.05', target: '26.11'), node,
          render: render));
      expect(failure, isNull);
      expect(node.log, [
        'read',
        'write',
        addChannel,
        updateChannel,
        updateLock,
        'nixos-rebuild switch --impure',
        'wait, check',
      ]);
      expect(node.files, await render('26.11'));
    });

    test('a downgrade takes the same steps', () async {
      final node = FakeNode(files: await render('26.11'));
      final (failure, _) = await capture(() => upgradeNode(
          plan('n', '26.11', target: '26.05', allowDowngrade: true), node,
          render: render));
      expect(failure, isNull);
      expect(node.log, contains('nixos-rebuild switch --impure'));
      expect(node.files, await render('26.05'));
    });

    test('undeployed changes stop the node before it is changed', () async {
      final files = {...await render('26.05'), flakePath: 'edited'};
      final node = FakeNode(files: files);
      final (failure, printed) = await capture(() => upgradeNode(
          plan('n', '26.05', target: '26.11'), node,
          render: render));
      expect('$failure', 'check for undeployed changes');
      expect(node.log, ['read']);
      expect(node.files, files);
      expect(printed, contains('n: $flakePath differs from the project.'));
      expect(printed, isNot(contains(configurationPath)));
    });

    test('--force skips the check for undeployed changes', () async {
      final node = FakeNode(check: checkOutput(version: '26.11.1.a (Z)'));
      final (failure, _) = await capture(() => upgradeNode(
          plan('n', '26.05', target: '26.11'), node,
          render: render, force: true));
      expect(failure, isNull);
      expect(node.log.first, 'write');
      expect(node.files, await render('26.11'));
    });

    test('a failed command stops the node and gives its exit status',
        () async {
      final node = FakeNode(
          results: {updateLock: const SshCommandResult('no network', 1)});
      final (failure, printed) = await capture(
          () => upgradeNode(plan('n', '26.05'), node, render: render));
      expect('$failure', 'nix flake update, exit 1');
      expect(node.log, [updateLock]);
      expect(printed, contains('n: no network'));
    });

    test('a check that finds another release is a failure', () async {
      final node = FakeNode(check: checkOutput(version: '25.11.1.a (X)'));
      final (failure, printed) = await capture(
          () => upgradeNode(plan('n', '26.05'), node, render: render));
      expect('$failure', 'verify');
      expect(printed,
          contains('n: expected NixOS 26.05, found 25.11.1.a (X)'));
    });

    test('failed units and a new kernel are printed, not a failure', () async {
      final node = FakeNode(
          check: checkOutput(
              currentKernel: '/nix/store/b',
              units: 'nginx.service loaded failed failed Nginx\n'));
      final (failure, printed) = await capture(
          () => upgradeNode(plan('n', '26.05'), node, render: render));
      expect(failure, isNull);
      expect(printed, contains('WARNING! n: failed units: nginx.service'));
      expect(printed, contains('n: reboot needed to use the new kernel'));
    });

    test('an error is printed and returned as a failure of its step',
        () async {
      final node = FakeNode();
      final (failure, printed) = await capture(() => upgradeNode(
          plan('n', '26.05', target: '26.11'), node,
          render: (_) => throw Exception('no template')));
      expect('$failure', 'check for undeployed changes, error');
      expect(printed, contains('ERROR! n: no template'));
      expect(node.log, isEmpty);
    });

    test('a refused node is never changed', () async {
      final node = FakeNode();
      await expectLater(
          upgradeNode(plan('n', '26.11', target: '26.05'), node,
              render: render, force: true),
          throwsArgumentError);
      expect(node.log, isEmpty);
    });
  });

  group('upgradeNodes', () {
    final upgrades = [
      for (final name in ['a', 'b', 'c']) plan(name, '26.05'),
    ];

    test('one node at a time, in order', () async {
      final log = <String>[];
      final (succeeded, printed) =
          await capture(() => upgradeNodes(upgrades, (upgrade) async {
                log.add('${upgrade.node.name} starts');
                await Future<void>.delayed(const Duration(milliseconds: 5));
                log.add('${upgrade.node.name} ends');
                return null;
              }));
      expect(succeeded, isTrue);
      expect(log, [
        for (final name in ['a', 'b', 'c']) ...['$name starts', '$name ends'],
      ]);
      expect(printed, '- Upgraded: a, b, c');
    });

    test('stops at the first failure and says what was done', () async {
      final started = <String>[];
      final (succeeded, printed) =
          await capture(() => upgradeNodes(upgrades, (upgrade) async {
                started.add(upgrade.node.name);
                return upgrade.node.name == 'b'
                    ? const UpgradeFailure('nixos-rebuild', 'exit 1')
                    : null;
              }));
      expect(succeeded, isFalse);
      expect(started, ['a', 'b']);
      expect(
          printed,
          '- Upgraded: a\n'
          '- Failed: b (nixos-rebuild, exit 1)\n'
          '- Not started: c');
    });
  });

  test('SshNodeAccess: commands, and files that exist or not', () async {
    final env = await SshdKeyFileTestEnv.start();
    addTearDown(env.stop);
    final access = SshNodeAccess(
        env.dir,
        ClusterNode('local', '127.0.0.1', 1, 'test-key')..username = env.user,
        port: env.port);

    final file = path.join(env.dir.path, 'a.nix');
    final missing = path.join(env.dir.path, 'missing.nix');
    await access.writeFiles({file: 'åäö, a longer first text\r\n'});
    await access.writeFiles({file: 'åäö\r\n'});
    expect(await access.readFiles([file, missing]),
        {file: 'åäö\r\n', missing: null});

    final result = await access.run('echo out; exit 3', waitForSsh: true);
    expect(result.output, 'out\n');
    expect(result.exitStatus, 3);
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));

  // Runs the real CLI entry point, so it compiles nix-infra once per test.
  group('the command line', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('nix_infra_upgr_'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<(int, String)> upgradeNixos(String group, String version) async {
      const passThrough = ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'];
      final r = await Process.run(
        Platform.resolvedExecutable,
        [
          'run', '--verbosity=error', 'bin/nix_infra.dart', //
          group, 'upgrade-nixos', '-d', dir.path, '--ssh-key=test-key',
          '--batch', '--target=x', '--nixos-version=$version',
        ],
        environment: {
          for (final name in passThrough) name: ?Platform.environment[name],
        },
        includeParentEnvironment: false,
      );
      return (r.exitCode, '${r.stdout}${r.stderr}');
    }

    for (final group in ['fleet', 'cluster']) {
      test('$group: an invalid version is a usage error', () async {
        final (exitCode, output) = await upgradeNixos(group, '26.5');
        expect(exitCode, 64, reason: output);
        expect(output, contains('Invalid --nixos-version "26.5"'));
        expect(output, contains('--allow-downgrade'));
      });
    }

    test('a valid version gets past the arguments', () async {
      final (exitCode, output) = await upgradeNixos('fleet', '26.05');
      expect(exitCode, 1, reason: output);
      expect(output, contains('No provider configuration found'));
    });
  }, timeout: const Timeout(Duration(minutes: 2)));
}
