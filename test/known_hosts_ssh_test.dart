// The check of the host key by the connections of nix-infra, with dartssh2 and
// with the program `ssh`, against a local `sshd` with chosen host keys. The
// file itself is tested in known_hosts_test.dart.
//
// Skipped when `ssh-keygen` or `sshd` cannot be found.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:nix_infra/known_hosts.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/ssh_agent.dart' show sshKeyFingerprint;
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

const _timeout = Duration(seconds: 10);

void main() {
  group('against a local sshd', () {
    late SshdKeyFileTestEnv env;
    late ClusterNode node;
    late List<String> printed;

    setUpAll(() async {
      env = await SshdKeyFileTestEnv.start();
      node = ClusterNode('local', '127.0.0.1', 1, 'test-key')
        ..username = env.user;
    });

    tearDownAll(() => env.stop());

    File knownHosts() => File('${env.dir.path}/known_hosts');

    setUp(() {
      if (knownHosts().existsSync()) knownHosts().deleteSync();
      printed = [];
      hostKeySink = printed.add;
      hostKeyMode = HostKeyMode.record;
    });

    tearDown(() => hostKeyMode = HostKeyMode.record);

    /// The type and the base64 text of the host key of sshd.
    String hostKey(String type) =>
        env.hostKeyFile(type).readAsStringSync().split(' ').take(2).join(' ');

    String fingerprint(String type) =>
        sshKeyFingerprint(base64.decode(hostKey(type).split(' ')[1]));

    String line(String type) => '[127.0.0.1]:${env.port} ${hostKey(type)}\n';

    Future<String> byCommand() => runCommandOverSsh(env.dir, node, 'echo ok',
        port: env.port, connectTimeout: _timeout);

    Future<String> byClient() async {
      final socket = await waitAndGetSshConnection(node, port: env.port);
      final client = await getSshClient(env.dir, node, socket,
          timeout: _timeout, port: env.port);
      try {
        return (await runWithStatus(client, 'echo ok')).output;
      } finally {
        await closeSshQuietly(client);
      }
    }

    /// The host key was refused, and the server saw no attempt to log in.
    Future<void> expectRefused(
        Future<String> Function() connect, Matcher error) async {
      final file = knownHosts();
      final before = file.existsSync() ? file.readAsStringSync() : null;
      await expectLater(connect(), throwsA(error));
      expect(file.existsSync() ? file.readAsStringSync() : null, before);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(env.sshdLog, contains('Connection from'));
      expect(env.sshdLog, isNot(contains('userauth-request')));
      expect(env.sshdLog, isNot(contains('publickey')));
    }

    for (final (name, connect) in [
      ('runCommandOverSsh', byCommand),
      ('getSshClient', byClient),
    ]) {
      group(name, () {
        test('the first connection records the key, the second passes',
            () async {
          await env.restart();
          expect(await connect(), 'ok\n');
          expect(knownHosts().readAsStringSync(), line('ed25519'));
          expect(printed.single, contains(fingerprint('ed25519')));

          expect(await connect(), 'ok\n');
          hostKeyMode = HostKeyMode.strict;
          expect(await connect(), 'ok\n');
          expect(knownHosts().readAsStringSync(), line('ed25519'));
          expect(printed, hasLength(1));
        });

        test('a changed key stops the connection before the login', () async {
          await env.restart();
          await connect();
          final old = fingerprint('ed25519');
          await env.restart(newKeys: true, logLevel: 'DEBUG1');
          await expectRefused(
              connect,
              isA<HostKeyMismatchException>()
                  .having((e) => e.recorded.single.fingerprint, 'recorded', old)
                  .having((e) => e.offered.fingerprint, 'offered',
                      fingerprint('ed25519'))
                  .having((e) => '$e', 'text',
                      startsWith('The host key of local (127.0.0.1)')));
        });

        test('strict: an unknown machine stops before the login', () async {
          await env.restart(logLevel: 'DEBUG1');
          hostKeyMode = HostKeyMode.strict;
          await expectRefused(
              connect,
              isA<HostKeyUnknownException>().having((e) => '$e', 'text',
                  startsWith('No host key is recorded for local. Run: ')));
        });

        test('a broken line stops the connection', () async {
          await env.restart();
          knownHosts().writeAsStringSync('127.0.0.1 ssh-ed25519\n');
          await expectLater(connect(),
              throwsA(isA<KnownHostsFileException>()));
        });
      });
    }

    test('Ed25519 is recorded when the server has several keys', () async {
      await env.restart(hostKeys: ['rsa', 'ecdsa', 'ed25519']);
      expect(await byCommand(), 'ok\n');
      expect(knownHosts().readAsStringSync(), line('ed25519'));
    });

    for (final type in ['rsa', 'ecdsa', 'ed25519']) {
      test('the recorded $type key of a server with several keys passes',
          () async {
        await env.restart(hostKeys: ['ed25519', 'ecdsa', 'rsa']);
        knownHosts().writeAsStringSync(line(type));
        hostKeyMode = HostKeyMode.strict;
        expect(await byCommand(), 'ok\n');
      });
    }

    test('a server that no longer has the recorded type is refused', () async {
      await env.restart(hostKeys: ['ed25519', 'ecdsa']);
      knownHosts().writeAsStringSync(line('ecdsa'));
      await env.restart(logLevel: 'DEBUG1');
      await expectRefused(byCommand, isA<HostKeyMismatchException>());
    });

    test('first connections at once give one line', () async {
      await env.restart();
      await Future.wait([for (var i = 0; i < 5; i++) byCommand()]);
      expect(knownHosts().readAsStringSync(), line('ed25519'));
      expect(printed, hasLength(1));
    });

    test('fetchHostKey reads the key without a login or a line', () async {
      await env.restart(logLevel: 'DEBUG1');
      final Uint8List key =
          await fetchHostKey(env.dir, node, port: env.port);
      expect(sshKeyFingerprint(key), fingerprint('ed25519'));
      expect(knownHosts().existsSync(), isFalse);
      expect(env.sshdLog, isNot(contains('publickey')));

      final closed = await freeLocalPort();
      await expectLater(
          fetchHostKey(env.dir, node, port: closed),
          throwsA(isA<Exception>().having(
              (e) => '$e', 'text', contains('Connection refused'))));
    });
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));

  test('hostKeyErrorOf finds the error inside those of dartssh2', () {
    const error = HostKeyUnknownException('a', '10.0.0.1');
    expect(
        hostKeyErrorOf(SSHAuthAbortError('closed', SSHInternalError(error))),
        same(error));
    expect(hostKeyErrorOf(SSHAuthFailError('x')), isNull);
  });
}
