// The file `<project>/known_hosts` (lib/known_hosts.dart). The connections
// that use it are in known_hosts_ssh_test.dart.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:nix_infra/known_hosts.dart';
import 'package:nix_infra/ssh_agent.dart' show sshKeyFingerprint;
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

/// An Ed25519 key blob made of [seed]. Nothing checks that it is a real key.
Uint8List _key(int seed) {
  final type = ascii.encode('ssh-ed25519');
  return Uint8List.fromList(
      [0, 0, 0, type.length, ...type, 0, 0, 0, 32, ...List.filled(32, seed)]);
}

String _line(String host, int seed) =>
    '$host ssh-ed25519 ${base64.encode(_key(seed))}';

ClusterNode _node(String name, String address) =>
    ClusterNode(name, address, 1, 'key');

void main() {
  late Directory project;
  late File file;
  late List<String> printed;
  final web = _node('web1', '10.0.0.1');

  setUp(() {
    project = Directory.systemTemp.createTempSync('nix_infra_known_hosts_');
    file = File('${project.path}/known_hosts');
    printed = [];
    hostKeySink = printed.add;
    hostKeyMode = HostKeyMode.record;
  });

  tearDown(() {
    hostKeyMode = HostKeyMode.record;
    project.deleteSync(recursive: true);
  });

  List<String> fingerprints(ClusterNode node) => [
        for (final key in recordedHostKeys(project, node)) key.fingerprint,
      ];

  /// What the folder has besides the lock file.
  List<String> files() => [
        for (final entry in project.listSync())
          if (!entry.path.endsWith('.known_hosts.lock'))
            entry.path.split('/').last,
      ];

  test('the first key is recorded and printed, the same key then passes',
      () async {
    expect(recordedHostKeys(project, web), isEmpty);
    await checkHostKey(project, web, _key(1));
    expect(file.readAsStringSync(), '${_line('10.0.0.1', 1)}\n');
    expect(printed, [
      'Recorded the host key of web1 (10.0.0.1) in known_hosts: '
          '${sshKeyFingerprint(_key(1))} (ssh-ed25519)'
    ]);

    await checkHostKey(project, web, _key(1));
    expect(file.readAsStringSync(), '${_line('10.0.0.1', 1)}\n');
    expect(printed, hasLength(1));
    expect(files(), ['known_hosts']);
  });

  test('another key is refused in both modes, and nothing is written',
      () async {
    final text = '${_line('10.0.0.1', 1)}\n';
    file.writeAsStringSync(text);
    for (final mode in HostKeyMode.values) {
      hostKeyMode = mode;
      await expectLater(
          checkHostKey(project, web, _key(2)),
          throwsA(isA<HostKeyMismatchException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('web1 (10.0.0.1)'),
                contains('Recorded: ${sshKeyFingerprint(_key(1))}'),
                contains('Offered:  ${sshKeyFingerprint(_key(2))}'),
                contains('reinstalled'),
                contains('someone between'),
                endsWith('nix-infra ssh-key forget-host --target=web1'),
                isNot(contains(project.path)),
              ))));
    }
    await expectLater(recordHostKey(project, web, _key(2)),
        throwsA(isA<HostKeyMismatchException>()));
    expect(file.readAsStringSync(), text);
    expect(printed, isEmpty);
  });

  test('strict: an unknown machine is refused, and nothing is written',
      () async {
    hostKeyMode = HostKeyMode.strict;
    await expectLater(
        checkHostKey(project, web, _key(1)),
        throwsA(isA<HostKeyUnknownException>().having(
            (e) => e.message,
            'message',
            allOf(
              startsWith('No host key is recorded for web1. Run: '
                  'nix-infra ssh-key record-host --target=web1'),
              contains('10.0.0.1'),
              contains(sshKeyFingerprint(_key(1))),
            ))));
    expect(project.listSync(), isEmpty);
  });

  test('the command in a message quotes the name for a shell', () {
    expect(const HostKeyUnknownException("it's a", '10.0.0.1').message,
        contains(r"--target='it'\''s a'"));
  });

  test('a revoked key is refused', () async {
    file.writeAsStringSync('@revoked ${_line('10.0.0.1', 1)}\n');
    await expectLater(
        checkHostKey(project, web, _key(1)),
        throwsA(isA<HostKeyMismatchException>()
            .having((e) => e.message, 'message', contains('revoked'))));
  });

  test('whole addresses are compared', () async {
    final other = _node('web10', '10.0.0.10');
    await checkHostKey(project, other, _key(10));
    expect(recordedHostKeys(project, web), isEmpty);
    await checkHostKey(project, web, _key(1));

    expect(await forgetHostKeys(project, web),
        [(type: 'ssh-ed25519', fingerprint: sshKeyFingerprint(_key(1)))]);
    expect(recordedHostKeys(project, web), isEmpty);
    expect(fingerprints(other), [sshKeyFingerprint(_key(10))]);
  });

  test('an IPv6 address is recorded in the form that ssh uses', () async {
    final node = _node('six', '2001:DB8:0:0:0:0:0:1');
    await checkHostKey(project, node, _key(6));
    expect(file.readAsStringSync(), '${_line('2001:db8::1', 6)}\n');
    await checkHostKey(project, _node('six', '2001:db8::1'), _key(6));
    expect(printed, hasLength(1));
    expect(await forgetHostKeys(project, node), hasLength(1));
  });

  test('a host name is recorded, a bad address is refused', () async {
    await checkHostKey(project, _node('a', 'Node.example.com'), _key(3));
    expect(file.readAsStringSync(), startsWith('node.example.com ssh-ed25519'));
    for (final address in ['10.0.0.*', 'a b', '-oProxyCommand=x', 'a,b']) {
      await expectLater(checkHostKey(project, _node('a', address), _key(3)),
          throwsA(anything), reason: address);
    }
  });

  test('comments, blank lines and other lines are kept', () async {
    final before = '# the web servers\n\n${_line('10.0.0.1', 1)} web1\n'
        '\n# others\n${_line('10.0.0.2', 2)}'; // no line break at the end
    file.writeAsStringSync(before);
    await checkHostKey(project, _node('c', '10.0.0.3'), _key(3));
    expect(file.readAsStringSync(), '$before\n${_line('10.0.0.3', 3)}\n');

    await forgetHostKeys(project, web);
    expect(
        file.readAsStringSync(),
        '# the web servers\n\n\n# others\n${_line('10.0.0.2', 2)}\n'
        '${_line('10.0.0.3', 3)}\n');
  });

  test('forgetting an unknown machine changes nothing', () async {
    expect(await forgetHostKeys(project, web), isEmpty);
    expect(project.listSync(), isEmpty);
  });

  group('a file that cannot be used is an error in both modes', () {
    Future<void> expectError(Matcher message) async {
      for (final mode in HostKeyMode.values) {
        hostKeyMode = mode;
        await expectLater(
            checkHostKey(project, web, _key(1)),
            throwsA(isA<KnownHostsFileException>().having((e) => e.message,
                'message', allOf(message, isNot(contains(project.path))))));
      }
      await expectLater(forgetHostKeys(project, web),
          throwsA(isA<KnownHostsFileException>()));
      expect(printed, isEmpty);
    }

    for (final (what, line) in [
      ('a line that was cut', '10.0.0.1 ssh-ed25519'),
      ('a key that is not base64', '10.0.0.1 ssh-ed25519 AAAA*'),
      ('a key of another type', _line('10.0.0.1', 1).replaceFirst('ssh-', 'x')),
      ('a mark of a merge conflict', '<<<<<<< HEAD'),
      ('a hashed name that cannot be read', _line('|2|abc|def', 1)),
    ]) {
      test(what, () async {
        final text = '# keys\n${_line('10.0.0.2', 2)}\n$line\n';
        file.writeAsStringSync(text);
        await expectError(contains('line 3 '));
        expect(file.readAsStringSync(), text);
      });
    }

    test('a folder in its place', () async {
      Directory(file.path).createSync();
      await expectError(contains('cannot be read'));
    });

    test('a file without read permission', () async {
      file.writeAsStringSync('${_line('10.0.0.1', 1)}\n');
      Process.runSync('chmod', ['000', file.path]);
      await expectError(contains('cannot be read'));
    }, skip: Process.runSync('id', ['-u']).stdout.toString().trim() == '0'
        ? 'root reads every file'
        : false);

    test('a link to a file that does not exist', () async {
      Link(file.path).createSync('${project.path}/gone');
      await expectError(contains('cannot be read'));
    });
  });

  test('a folder that cannot be written is an error without its path',
      () async {
    Process.runSync('chmod', ['500', project.path]);
    addTearDown(() => Process.runSync('chmod', ['700', project.path]));
    await expectLater(
        checkHostKey(project, web, _key(1)),
        throwsA(isA<KnownHostsFileException>().having(
            (e) => e.message,
            'message',
            allOf(contains('cannot be written'),
                isNot(contains(project.path))))));
  }, skip: Process.runSync('id', ['-u']).stdout.toString().trim() == '0'
      ? 'root writes every file'
      : false);

  test('a symbolic link stays, and its file gets the key', () async {
    final target = File('${project.path}/shared')..writeAsStringSync('');
    Link(file.path).createSync(target.path);
    await checkHostKey(project, web, _key(1));
    expect(FileSystemEntity.isLinkSync(file.path), isTrue);
    expect(target.readAsStringSync(), '${_line('10.0.0.1', 1)}\n');
  });

  test('twenty keys recorded at once are all there', () async {
    final nodes = [
      for (var i = 1; i <= 20; i++) (_node('n$i', '10.0.1.$i'), _key(i)),
    ];
    await Future.wait([
      for (final (node, key) in nodes) checkHostKey(project, node, key),
      // The same machine twice gives one line.
      for (final (node, key) in nodes) checkHostKey(project, node, key),
    ]);
    for (final (node, key) in nodes) {
      expect(fingerprints(node), [sshKeyFingerprint(key)]);
    }
    expect(file.readAsLinesSync(), hasLength(20));
    expect(printed, hasLength(20));
    expect(files(), ['known_hosts']);
  });

  test('a key recorded by another process during the wait is not lost',
      () async {
    final lock = File('${project.path}/.known_hosts.lock');
    // Holds the lock, and adds a line of its own before it lets go.
    final script = File('${project.path}/hold.dart')..writeAsStringSync('''
import 'dart:io';
void main(List<String> args) {
  final lock = File(args[0]).openSync(mode: FileMode.append)
    ..lockSync(FileLock.blockingExclusive);
  stdout.writeln('locked');
  sleep(const Duration(milliseconds: 500));
  File(args[1]).writeAsStringSync(args[2]);
  lock.closeSync();
}
''');
    final other = await Process.start(Platform.resolvedExecutable, [
      script.path, lock.path, file.path, '${_line('10.0.0.2', 2)}\n', //
    ]);
    await other.stdout.transform(utf8.decoder).first;
    await checkHostKey(project, web, _key(1));
    expect(await other.exitCode, 0);
    expect(file.readAsStringSync(),
        '${_line('10.0.0.2', 2)}\n${_line('10.0.0.1', 1)}\n');
  });
}
