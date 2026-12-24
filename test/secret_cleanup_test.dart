// The unused secrets on a node: removed after a successful rebuild, else only
// listed. The files are in a temporary folder that a local `sshd` serves over
// SFTP; the rebuild is a function of the test.
//
// Skipped when `ssh-keygen` or `sshd` cannot be found.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:nix_infra/secret_cleanup.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

void main() {
  group('against a local sshd', () {
    late SshdKeyFileTestEnv env;
    late Directory folder;
    late List<String> printed;

    ClusterNode nodeOf(String name) =>
        ClusterNode(name, '127.0.0.1', 1, 'test-key')..username = env.user;

    setUpAll(() async => env = await SshdKeyFileTestEnv.start());
    tearDownAll(() async => env.stop());

    setUp(() {
      printed = [];
      folder = Directory(path.join(env.dir.path, 'secrets-on-node'))
        ..createSync();
      for (final name in ['used', 'old-b', 'old-a']) {
        File(path.join(folder.path, name)).writeAsStringSync('encrypted');
      }
      Directory(path.join(folder.path, 'a-folder')).createSync();
    });
    tearDown(() => folder.deleteSync(recursive: true));

    List<String> files() => [
          for (final file in folder.listSync().whereType<File>())
            path.basename(file.path),
        ]..sort();

    /// Runs [body] and keeps what it prints, without the empty lines of
    /// waitAndGetSshConnection.
    Future<void> capture(Future<void> Function() body) => runZoned(body,
        zoneSpecification: ZoneSpecification(print: (_, _, _, line) {
          if (line.isNotEmpty) printed.add(line);
        }));

    /// A rebuild that succeeds on the nodes [succeeds], and else throws.
    RebuildNodes rebuildOn(Set<String> succeeds) =>
        (workingDir, nodes, {onSuccess}) async {
          expect(files(), ['old-a', 'old-b', 'used'],
              reason: 'nothing is removed before the rebuild');
          for (final node in nodes) {
            if (succeeds.contains(node.name)) onSuccess?.call(node);
          }
          if (nodes.any((node) => !succeeds.contains(node.name))) {
            throw Exception('nixos-rebuild failed');
          }
        };

    Future<void> rebuild(
      List<ClusterNode> nodes,
      ExpectedSecrets expected, {
      required Set<String> succeeds,
      int? port,
    }) =>
        capture(() => rebuildAndRemoveUnusedSecrets(env.dir, nodes, expected,
            rebuild: rebuildOn(succeeds),
            port: port ?? env.port,
            folder: folder.path));

    test('removes and lists them after a successful rebuild', () async {
      await rebuild([nodeOf('web-1')], {
        'web-1': ['used', 'missing-locally']
      }, succeeds: {
        'web-1'
      });
      expect(files(), ['used']);
      expect(printed, [
        '- Removed the unused secret "old-a" from web-1',
        '- Removed the unused secret "old-b" from web-1',
      ]);
    });

    test('removes nothing after a failed rebuild', () async {
      await expectLater(
        rebuild([nodeOf('web-1')], {'web-1': []}, succeeds: {}),
        throwsA(isA<Exception>()),
      );
      expect(files(), ['old-a', 'old-b', 'used']);
      expect(printed, isEmpty);
    });

    test('a node that was rebuilt is cleaned when another one failed',
        () async {
      await expectLater(
        rebuild([
          nodeOf('web-1'),
          nodeOf('web-2')
        ], {
          'web-1': [],
          'web-2': ['used', 'old-a']
        }, succeeds: {
          'web-2'
        }),
        throwsA(isA<Exception>()
            .having((e) => '$e', 'text', contains('nixos-rebuild failed'))),
      );
      expect(files(), ['old-a', 'used']);
      expect(printed, ['- Removed the unused secret "old-b" from web-2']);
    });

    test('removes nothing when the secrets of the node are unknown', () async {
      await rebuild([nodeOf('web-1'), nodeOf('web-2')], {'web-1': null},
          succeeds: {'web-1', 'web-2'});
      expect(files(), ['old-a', 'old-b', 'used']);
      expect(printed, isEmpty);
    });

    test('an error of the removal is a warning', () async {
      final node = nodeOf('web-1');
      File(env.keyFile('test-key')).renameSync(env.keyFile('moved'));
      addTearDown(() =>
          File(env.keyFile('moved')).renameSync(env.keyFile('test-key')));
      await rebuild([node], {'web-1': []}, succeeds: {'web-1'});
      expect(files(), ['old-a', 'old-b', 'used']);
      expect(printed.single,
          startsWith('- WARNING! The unused secrets were not removed from '
              'web-1: '));
    });

    test('without a rebuild they stay and are listed', () async {
      await capture(() => reportUnusedSecrets(
          env.dir,
          [nodeOf('web-1'), nodeOf('web-2'), nodeOf('web-3')],
          {
            'web-1': ['used'],
            'web-2': ['used', 'old-a', 'old-b'],
            'web-3': null,
          },
          port: env.port,
          folder: folder.path));
      expect(files(), ['old-a', 'old-b', 'used']);
      expect(printed, [
        '- These unused secrets stay on web-1, because it was not rebuilt: '
            '"old-a", "old-b". The next deploy-apps with --rebuild removes '
            'them.'
      ]);
    });

    test('a node without the folder has no unused secrets', () async {
      await capture(() => reportUnusedSecrets(
          env.dir, [nodeOf('web-1')], {'web-1': []},
          port: env.port, folder: path.join(folder.path, 'none')));
      expect(printed, isEmpty);
    });
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));
}
