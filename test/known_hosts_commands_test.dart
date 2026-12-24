// `nix-infra ssh-key record-host` and `forget-host`, and the host keys that
// `destroy` and `provision` forget (lib/provision.dart).
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:nix_infra/ssh_agent.dart' show sshKeyFingerprint;
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

import '../bin/commands/ssh_key.dart';
import 'support/ssh_test_env.dart';

/// Has [names] as servers, and destroys all but `stuck`.
class _Provider implements InfrastructureProvider {
  _Provider(this.names);

  final List<String> names;
  final destroyed = <int>[];

  @override
  String get providerName => 'Fake';

  @override
  bool get supportsDestroyServer => true;

  @override
  Future<Iterable<ClusterNode>> getServers({List<String>? only}) async =>
      [for (final name in names) ClusterNode(name, '192.0.2.99', 0, 'k')];

  @override
  Future<void> destroyServer(int id) async {
    if (id == 3) throw Exception('locked');
    destroyed.add(id);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

/// Runs [body] and returns its error, or null, and the lines it printed.
Future<(Object?, List<String>)> _capture(Future<void> Function() body) async {
  final lines = <String>[];
  final error = await runZoned<Future<Object?>>(() async {
    try {
      await body();
      return null;
    } catch (e) {
      return e;
    }
  }, zoneSpecification: ZoneSpecification(print: (_, _, _, l) => lines.add(l)));
  return (error, lines);
}

void main() {
  const key = 'ssh-ed25519 '
      'AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f';

  group('destroyNodes and forgetOldHostKeys', () {
    late Directory dir;
    late File knownHosts;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nix_infra_known_hosts_');
      knownHosts = File('${dir.path}/known_hosts')
        ..writeAsStringSync('192.0.2.1 $key\n192.0.2.10 $key\n'
            '192.0.2.2 $key\n192.0.2.3 $key\n');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('only the keys of destroyed servers are forgotten', () async {
      final provider = _Provider(['a', 'stuck']);
      final (error, lines) = await _capture(() => destroyNodes(
          dir,
          [
            ClusterNode('a', '192.0.2.1', 1, 'k'),
            ClusterNode('gone', '192.0.2.2', 2, 'k'),
            ClusterNode('stuck', '192.0.2.3', 3, 'k'),
          ],
          provider: provider));
      expect('$error', contains('locked'));
      expect(provider.destroyed, [1]);
      expect(knownHosts.readAsStringSync(),
          '192.0.2.10 $key\n192.0.2.2 $key\n192.0.2.3 $key\n');
      expect(lines.join('\n'),
          contains('Forgot the old host key of 192.0.2.1 (a): SHA256:'));
    });

    test('a file that cannot be used does not fail a destroy', () async {
      knownHosts.writeAsStringSync('broken\n');
      final provider = _Provider(['a']);
      final (error, lines) = await _capture(() => destroyNodes(
          dir, [ClusterNode('a', '192.0.2.1', 1, 'k')],
          provider: provider));
      expect(error, isNull);
      expect(provider.destroyed, [1]);
      expect(lines.join('\n'),
          contains('WARNING! The host key of a was not forgotten.'));
      expect(knownHosts.readAsStringSync(), 'broken\n');
    });

    test('a project without the file gets none', () async {
      knownHosts.deleteSync();
      await forgetOldHostKeys(dir, [ClusterNode('a', '192.0.2.1', 1, 'k')]);
      expect(dir.listSync(), isEmpty);
    });
  });

  group('ssh-key', () {
    late SshdKeyFileTestEnv env;

    setUpAll(() async {
      env = await SshdKeyFileTestEnv.start();
      File('${env.dir.path}/servers.yaml').writeAsStringSync('''
servers:
  local:
    ip: 127.0.0.1
    ssh_key: ./ssh/test-key
  other:
    ip: 192.0.2.10
    ssh_key: ./ssh/test-key
''');
    });
    tearDownAll(() => env.stop());

    Future<(Object?, List<String>)> sshKey(String command, String target) =>
        _capture(() => (CommandRunner<void>('nix-infra', '')
                  ..addCommand(SshKeyCommand(recordHostPort: env.port)))
                .run([
              'ssh-key', '-d', env.dir.path, command, '--target=$target', //
            ]));

    String fingerprint() => sshKeyFingerprint(base64.decode(
        env.hostKeyFile('ed25519').readAsStringSync().split(' ')[1]));

    test('record-host records and prints the key, and refuses another one',
        () async {
      final file = File('${env.dir.path}/known_hosts');
      final (error, lines) = await sshKey('record-host', 'local');
      expect(error, isNull);
      expect(
          lines.single,
          endsWith('local (127.0.0.1): ssh-ed25519 ${fingerprint()} '
              '[recorded]'));
      final recorded = file.readAsStringSync();
      expect(recorded, startsWith('[127.0.0.1]:${env.port} ssh-ed25519 '));

      final (_, again) = await sshKey('record-host', 'local');
      expect(again.single, endsWith('[was recorded already]'));

      await env.restart(newKeys: true);
      final (changed, output) = await sshKey('record-host', 'local');
      expect('$changed', contains('No host key was recorded for local'));
      expect(output.join('\n'),
          contains('nix-infra ssh-key forget-host --target=local'));
      expect(output.join('\n'), contains(fingerprint()));
      expect(file.readAsStringSync(), recorded);
    });

    test('forget-host removes the entry of the machine only', () async {
      final file = File('${env.dir.path}/known_hosts')
        ..writeAsStringSync('192.0.2.1 $key\n192.0.2.10 $key\n');
      final (error, lines) = await sshKey('forget-host', 'other');
      expect(error, isNull);
      expect(
          lines.single,
          allOf(contains('other (192.0.2.10): ssh-ed25519 SHA256:'),
              endsWith('[forgotten]')));
      expect(file.readAsStringSync(), '192.0.2.1 $key\n');

      final (_, again) = await sshKey('forget-host', 'other');
      expect(again.single, endsWith('no host key is recorded'));
    });
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));
}
