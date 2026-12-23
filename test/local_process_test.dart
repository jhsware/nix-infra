// runLocal of lib/local_process.dart, and createSshKeyPair of lib/ssh.dart,
// which uses it.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/local_process.dart';
import 'package:nix_infra/ssh.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'support/ssh_test_env.dart' show findSshTool;

Matcher _throwsText(Object text) =>
    throwsA(isA<Exception>().having((e) => '$e', 'text', text));

void main() {
  late Directory dir;

  setUp(() {
    final temp = Directory.systemTemp.createTempSync('nix_infra_local_');
    addTearDown(() => temp.deleteSync(recursive: true));
    dir = Directory(path.join(temp.path, r"my project's $folder"))
      ..createSync();
  });

  group('runLocal', () {
    test('passes the arguments and the environment as they are', () async {
      final out = path.join(dir.path, 'out');
      await runLocal(
          '/bin/sh', ['-c', r'printf "%s|" "$@" "$X" > "$0"', out, 'a b', '*'],
          environment: {'X': r"it's $HOME"});
      expect(File(out).readAsStringSync(), r"a b|*|it's $HOME|");
    });

    test('a program that reads stdin gets no input', () async {
      await runLocal('cat', []).timeout(const Duration(seconds: 10));
    });

    test('throws the exit status and stderr, without the arguments', () async {
      await expectLater(
          runLocal('/bin/sh', ['-c', 'echo oops >&2; exit 3']),
          _throwsText('Exception: `/bin/sh -c` failed (exit 3):\noops'));
    });
  });

  group('createSshKeyPair', () {
    final noSshKeygen =
        findSshTool('ssh-keygen') == null ? 'no ssh-keygen' : false;

    test('in a folder and with a name and e-mail that need no quotes',
        () async {
      await expectLater(
          () => createSshKeyPair(dir, r"me 'x' $HOME", 'my key'),
          prints(allOf(contains('ssh/my key is not encrypted'),
              contains('SSH agent'))));
      final key = File(path.join(dir.path, 'ssh', 'my key'));
      expect(key.statSync().modeString(), 'rw-------');
      expect(File('${key.path}.pub').readAsStringSync(),
          allOf(startsWith('ssh-ed25519 '), endsWith(" me 'x' \$HOME\n")));
      expect(key.parent.statSync().modeString(), 'rwx------');
      // No passphrase: ssh-keygen -y reads the key with an empty one.
      final read = await Process.run(
          findSshTool('ssh-keygen')!, ['-y', '-P', '', '-f', key.path]);
      expect(read.exitCode, 0, reason: '${read.stderr}');
    }, skip: noSshKeygen);

    test('keeps a key that exists', () async {
      final key = File(path.join(dir.path, 'ssh', 'k'))
        ..createSync(recursive: true)
        ..writeAsStringSync('mine');
      await expectLater(
          () => createSshKeyPair(dir, 'me', 'k'), prints(contains('k exists')));
      expect(key.readAsStringSync(), 'mine');
      expect(File('${key.path}.pub').existsSync(), isFalse);
    });

    test('refuses to replace a public key without its private key', () async {
      final pub = File(path.join(dir.path, 'ssh', 'k.pub'))
        ..createSync(recursive: true)
        ..writeAsStringSync('mine');
      await expectLater(createSshKeyPair(dir, 'me', 'k'),
          _throwsText(contains('ssh/k.pub exists without its private key')));
      expect(pub.readAsStringSync(), 'mine');
      expect(File(path.join(dir.path, 'ssh', 'k')).existsSync(), isFalse);
    });

    test('refuses a name that is not a file name', () async {
      for (final name in ['../x', '', 'a\nb']) {
        await expectLater(createSshKeyPair(dir, 'me', name),
            _throwsText(startsWith('Unsafe value for SSH key name ')));
      }
      expect(dir.listSync(), isEmpty);
    });
  });
}
