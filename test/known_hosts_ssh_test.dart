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

    final ssh = findSshTool('ssh');
    group('the program ssh', () {
      late Directory project;

      setUp(() {
        // A project folder that must be quoted for ssh. Not with `%`, which
        // sshCommand refuses in the path of a key file.
        project = Directory('${env.dir.path}/my "own" project\'s');
        if (project.existsSync()) project.deleteSync(recursive: true);
        project.createSync();
        Link('${project.path}/ssh').createSync('${env.dir.path}/ssh');

        // The user and the port of the test sshd, and no key or config of the
        // developer. HostKeyAlias: the address without the port, as for a
        // machine with port 22.
        final wrapper = File('${env.dir.path}/bin/ssh')
          ..createSync(recursive: true)
          ..writeAsStringSync('#!/bin/sh\n'
              'exec "$ssh" -F /dev/null -o User="${env.user}" '
              '-p ${env.port} -o HostKeyAlias=127.0.0.1 -o BatchMode=yes '
              '-o IdentitiesOnly=yes -o IdentityAgent=none "\$@"\n');
        expect(Process.runSync('chmod', ['755', wrapper.path]).exitCode, 0);
      });

      File file() => File('${project.path}/known_hosts');

      Future<Map<String, dynamic>> bySsh(
          {HostKeyMode mode = HostKeyMode.record,
          String command = 'echo ok'}) async {
        final result = await Process.run(
          Platform.resolvedExecutable,
          [
            'run', '--verbosity=error', 'test/support/run_ssh.dart', //
            project.path, mode.name, command,
          ],
          environment: {
            for (final name in const ['HOME', 'PUB_CACHE', 'TMPDIR'])
              if (Platform.environment[name] != null)
                name: Platform.environment[name]!,
            'PATH': '${env.dir.path}/bin:${Platform.environment['PATH']}',
          },
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return jsonDecode('${result.stdout}') as Map<String, dynamic>;
      }

      String bareLine(String type) => '127.0.0.1 ${hostKey(type)}\n';

      test('the first connection records the key, the second passes', () async {
        await env.restart();
        final first = await bySsh();
        expect(first['error'], isNull);
        expect(first['output'], 'ok\n');
        expect(file().readAsStringSync(), bareLine('ed25519'));
        expect((first['printed'] as List).single,
            contains(fingerprint('ed25519')));

        final second = await bySsh(mode: HostKeyMode.strict);
        expect(second, {
          'status': 0,
          'output': 'ok\n',
          'errors': '',
          'printed': <String>[],
          'error': null,
        });
      });

      test('a changed key stops ssh before the login', () async {
        await env.restart();
        await bySsh();
        final old = fingerprint('ed25519');
        final before = file().readAsStringSync();
        await env.restart(newKeys: true, logLevel: 'DEBUG1');
        for (final mode in HostKeyMode.values) {
          final result = await bySsh(mode: mode);
          expect(
              result['error'],
              allOf(
                  startsWith('HostKeyMismatchException: The host key of local '
                      '(127.0.0.1)'),
                  contains(old),
                  contains(fingerprint('ed25519')),
                  contains('ssh-ed25519'),
                  contains('forget-host')));
          expect(result['errors'], isEmpty);
          expect(result['output'], isEmpty);
        }
        expect(file().readAsStringSync(), before);
        expect(env.sshdLog, contains('Connection from'));
        expect(env.sshdLog, isNot(contains('userauth-request')));
      });

      test('strict: an unknown machine is refused without a connection',
          () async {
        await env.restart(logLevel: 'DEBUG1');
        // The connection that waited for the start of sshd is logged first.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final connections =
            'Connection from'.allMatches(env.sshdLog).length;
        final result = await bySsh(mode: HostKeyMode.strict);
        expect(result['error'], startsWith('HostKeyUnknownException: '));
        expect('Connection from'.allMatches(env.sshdLog).length, connections);
        expect(file().existsSync(), isFalse);
      });

      test('a warning that the remote command prints is passed on', () async {
        await env.restart();
        final frame = '@' * 60;
        final result = await bySsh(
            command: "printf '%s\\nREMOTE HOST IDENTIFICATION HAS CHANGED' "
                "'$frame' >&2; exit 255");
        expect(result['error'], isNull);
        expect(result['status'], 255);
        expect(result['errors'],
            contains('$frame\nREMOTE HOST IDENTIFICATION HAS CHANGED'));
      });

      for (final type in ['rsa', 'ecdsa', 'ed25519']) {
        test('a $type key that dartssh2 recorded, of a server with several',
            () async {
          await env.restart(hostKeys: [type]);
          await runCommandOverSsh(project, node, 'echo ok',
              port: env.port, connectTimeout: _timeout);
          expect(file().readAsStringSync(), line(type));
          file().writeAsStringSync(file()
              .readAsStringSync()
              .replaceFirst('[127.0.0.1]:${env.port}', '127.0.0.1'));

          await env.restart(hostKeys: ['ed25519', 'ecdsa', 'rsa']);
          final result = await bySsh(mode: HostKeyMode.strict);
          expect(result['error'], isNull);
          expect(result['output'], 'ok\n');
        });

        test('a $type key that ssh recorded, with dartssh2', () async {
          await env.restart(hostKeys: [type]);
          await bySsh();
          expect(file().readAsStringSync(), bareLine(type));

          await env.restart(hostKeys: ['ed25519', 'ecdsa', 'rsa']);
          hostKeyMode = HostKeyMode.strict;
          expect(
              await runCommandOverSsh(project, node, 'echo ok',
                  port: env.port, connectTimeout: _timeout),
              'ok\n');
        });
      }
    },
        skip: ssh == null ? 'ssh not on PATH' : false,
        timeout: const Timeout(Duration(minutes: 2)));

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
