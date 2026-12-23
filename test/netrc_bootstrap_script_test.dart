// The script of the netrc bootstrap (buildNetrcBootstrapScript), run in a
// temporary folder: its paths are moved there, and `systemd-creds` and
// `systemctl` are fakes on PATH. Nothing outside that folder is touched.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/cluster_node.dart';
import 'package:nix_infra/escape.dart';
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
    // `systemd-creds decrypt <file> -`: a file with "damaged" fails after a
    // part of the value was written.
    fakeTool('systemd-creds',
        'if grep -q damaged "\$2"; then\n'
        '  printf "machine half"; echo "cannot decrypt" >&2; exit 1\n'
        'fi\n'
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
    return Process.runSync('/bin/sh', ['-c', script], environment: {
      'PATH': '${inDir('bin')}:${Platform.environment['PATH']}',
    });
  }

  int mode(String name) => FileStat.statSync(inDir(name)).mode & 0x1ff;

  String netrc() => File(inDir('keys/combined-netrc')).readAsStringSync();
  bool daemonRestarted() => File(inDir('systemctl.log')).existsSync();
  List<String> keyFiles() => [
        for (final file in Directory(inDir('keys')).listSync())
          path.basename(file.path),
      ];

  test('combines the secrets, sets netrc-file and restarts the daemon', () {
    secret('one', 'machine one');
    secret('two', 'machine two');
    final result = run(['one', 'two']);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(netrc(), 'machine one\nmachine two\n');
    expect(mode('keys/combined-netrc'), 0x100, reason: 'mode 400');
    expect(keyFiles(), ['combined-netrc'], reason: 'no temporary file is left');
    expect(File(inDir('nix/nix.conf')).readAsStringSync(),
        'cores = 0\nnetrc-file = ${inDir('keys/combined-netrc')}\n');
    expect(File(inDir('systemctl.log')).readAsStringSync(),
        'restart nix-daemon\n');
  });

  test('the file is not readable for others while it is written', () {
    fakeTool('systemd-creds',
        'ls -ln "${inDir('keys')}"/.combined-netrc.* | cut -c1-10 '
        '>> "${inDir('modes.log')}"\n'
        'printf x');
    secret('one', 'x');
    secret('two', 'x');
    expect(run(['one', 'two']).exitCode, 0);
    expect(File(inDir('modes.log')).readAsStringSync(),
        '-rw-------\n-rw-------\n');
  });

  for (final names in [
    ['damaged-1', 'two'],
    ['two', 'damaged-1'],
  ]) {
    test('a secret that cannot be decrypted fails the script: $names', () {
      secret('damaged-1', 'damaged');
      secret('two', 'machine two');
      Directory(inDir('keys')).createSync();
      File(inDir('keys/combined-netrc')).writeAsStringSync('machine before\n');

      final result = run(names);
      expect(result.exitCode, 1);
      expect(
          result.stderr,
          'cannot decrypt\n'
          'The netrc secret "damaged-1" could not be decrypted\n');
      expect(result.stdout, isEmpty);
      // The file of the deployment before is still there, and no other.
      expect(netrc(), 'machine before\n');
      expect(keyFiles(), ['combined-netrc']);
      expect(daemonRestarted(), isFalse);
    });
  }

  test('a name is not read by the shell', () {
    const names = [
      'a b', "a'b", r'$(exit 7)', '`exit 7`', 'a;exit 7', 'a"b', r'a\b', //
      '-n & * > ran', '%s',
    ];
    for (final name in names) {
      secret(name, 'machine $name');
    }
    final result = run(names);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(netrc(), [for (final name in names) 'machine $name\n'].join());

    // Also in the error.
    for (final name in names) {
      secret(name, 'damaged');
      final result = run([name]);
      expect(result.exitCode, 1);
      expect(result.stderr,
          contains('The netrc secret ${quoteForMessage(name)} could not be '));
    }
  });

  test('a secret that is not on the node is skipped', () {
    secret('two', 'machine two');
    final result = run(['missing', 'two']);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(netrc(), 'machine two\n');
    expect(daemonRestarted(), isTrue);
  });

  test('nix.conf stays readable for every user', () {
    // As on NixOS: a link to a file in the store.
    File(inDir('nix/nix.conf')).renameSync(inDir('store-nix.conf'));
    Process.runSync('chmod', ['644', inDir('store-nix.conf')]);
    Link(inDir('nix/nix.conf')).createSync(inDir('store-nix.conf'));
    secret('one', 'machine one');
    expect(run(['one']).exitCode, 0);
    expect(FileSystemEntity.isLinkSync(inDir('nix/nix.conf')), isFalse);
    expect(mode('nix/nix.conf') & 0x24, 0x24, reason: 'r for group and others');
  });

  test('a daemon that does not restart fails the script', () {
    secret('one', 'machine one');
    fakeTool('systemctl', 'exit 5');
    expect(run(['one']).exitCode, 5);
  });
}
