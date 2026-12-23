// The script of the netrc bootstrap (buildNetrcBootstrapScript), run in a
// temporary folder: its paths are moved there, and `systemd-creds` and
// `systemctl` are fakes on PATH. Nothing outside that folder is touched.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/cluster_node.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory dir;

  String inDir(String name) => path.join(dir.path, name);

  void fakeTool(String name, String body) {
    final file = File(inDir('bin/$name'))
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\n$body\n');
    final chmod = Process.runSync('chmod', ['700', file.path]);
    expect(chmod.exitCode, 0);
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nix_infra_netrc_');
    Directory(inDir('secrets')).createSync();
    Directory(inDir('nix')).createSync();
    File(inDir('nix/nix.conf')).writeAsStringSync('cores = 0\n');
    // `systemd-creds decrypt <file> -`: a file with "damaged" fails.
    fakeTool('systemd-creds',
        'if grep -q damaged "\$2"; then echo "cannot decrypt" >&2; exit 1; fi\n'
        'printf %s "\$(cat "\$2")"');
    fakeTool('systemctl', 'echo "\$@" >> "${inDir('systemctl.log')}"');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  void secret(String name, String value) =>
      File(inDir('secrets/$name')).writeAsStringSync(value);

  ProcessResult run(List<String> names) {
    final script = buildNetrcBootstrapScript(names)
        .replaceAll('/root/secrets', inDir('secrets'))
        .replaceAll('/run/keys', inDir('keys'))
        .replaceAll('/etc/nix', inDir('nix'));
    return Process.runSync('bash', ['-c', script], environment: {
      'PATH': '${inDir('bin')}:${Platform.environment['PATH']}',
    });
  }

  String netrc() => File(inDir('keys/combined-netrc')).readAsStringSync();
  bool daemonRestarted() => File(inDir('systemctl.log')).existsSync();

  test('combines the secrets, sets netrc-file and restarts the daemon', () {
    secret('one', 'machine one');
    secret('two', 'machine two');
    final result = run(['one', 'two']);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(netrc(), 'machine one\nmachine two\n');
    expect(File(inDir('nix/nix.conf')).readAsStringSync(),
        'cores = 0\nnetrc-file = ${inDir('keys/combined-netrc')}\n');
    expect(File(inDir('systemctl.log')).readAsStringSync(),
        'restart nix-daemon\n');
  });

  test('a secret that cannot be decrypted fails the script', () {
    secret('one', 'damaged');
    secret('two', 'machine two');
    final result = run(['one', 'two']);
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('cannot decrypt'));
    expect(daemonRestarted(), isFalse);
  });

  test('a name is not read by the shell', () {
    const names = ['a b', "a'b", r'$(exit 7)', '`exit 7`', 'a;exit 7', 'a"b'];
    for (final name in names) {
      secret(name, 'machine $name');
    }
    final result = run(names);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(netrc(), [for (final name in names) 'machine $name\n'].join());
  });

  test('a secret that is not on the node is skipped', () {
    secret('two', 'machine two');
    final result = run(['missing', 'two']);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(netrc(), 'machine two\n');
    expect(daemonRestarted(), isTrue);
  });

  test('a daemon that does not restart fails the script', () {
    secret('one', 'machine one');
    fakeTool('systemctl', 'exit 5');
    expect(run(['one']).exitCode, 5);
  });
}
