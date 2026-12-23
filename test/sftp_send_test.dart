// sftpSend with placeholders, against a local `sshd` (as in
// ssh_exit_status_test.dart).
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

void main() {
  group('sftpSend', () {
    late SshdKeyFileTestEnv env;
    late SSHClient sshClient;
    late SftpClient sftp;

    setUpAll(() async {
      env = await SshdKeyFileTestEnv.start();
      final node = ClusterNode('local', '127.0.0.1', 1, 'test-key')
        ..username = env.user;
      final socket = await waitAndGetSshConnection(node, port: env.port);
      sshClient = await getSshClient(
        env.dir,
        node,
        socket,
        timeout: const Duration(seconds: 10),
      );
      sftp = await sshClient.sftp();
    });

    tearDownAll(() async {
      await closeSshQuietly(sshClient, sftp: sftp);
      await env.stop();
    });

    File file(String name, String contents) =>
        File(path.join(env.dir.path, name))..writeAsStringSync(contents);

    test('escapes values and inserts Nix code in a .nix file', () async {
      final local = file('local.nix', '{ a = "[%%x%%]"; b = [%%y%%]; }');
      final remote = file('remote.nix', 'old');
      await sftpSend(
        sftp,
        local.path,
        remote.path,
        substitutions: {'x': r'${c}'},
        nixExpressions: {'y': '[ "d" ]'},
      );
      expect(remote.readAsStringSync(), r'{ a = "\${c}"; b = [ "d" ]; }');
    });

    test('a file that becomes a .nix file on the node is Nix', () async {
      final local = file('node_type', '"[%%x%%]"');
      final remote = file('remote.nix', 'old');
      await sftpSend(sftp, local.path, remote.path, substitutions: {'x': '"'});
      expect(remote.readAsStringSync(), r'"\""');
    });

    test(
      'an unsafe value names the local file and keeps the remote file',
      () async {
        final local = file('local.nix', '{ a = [%%x%%]; }');
        final remote = file('remote.nix', 'old');
        await expectLater(
          sftpSend(
            sftp,
            local.path,
            remote.path,
            substitutions: {'x': '1; b = 2'},
          ),
          throwsA(
            isA<UnsafeValueException>().having(
              (e) => '$e',
              'text',
              contains(local.path),
            ),
          ),
        );
        expect(remote.readAsStringSync(), 'old');
      },
    );
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));
}
