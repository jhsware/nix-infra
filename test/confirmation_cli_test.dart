// The questions of the real CLI before destroy, provision and ssh-key remove
// change something: what is listed, and when the command stops.
//
// The project has a servers.yaml, so no request goes to a cloud provider. The
// addresses are of TEST-NET-1 (RFC 5737): nothing answers there.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'support/cli_process.dart';

const _timeout = Timeout(Duration(minutes: 3));

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nix_infra_confirm_');
    // Without the key files no connection is tried to read the system.
    File('${dir.path}/servers.yaml').writeAsStringSync('''
servers:
  etcd001:
    ip: 192.0.2.1
    ssh_key: ./ssh/missing
  web001:
    ip: 192.0.2.2
    ssh_key: ./ssh/missing
  web002:
    ip: 192.0.2.3
    ssh_key: ./ssh/missing
''');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  List<String> destroy(String target, {bool batch = false}) => [
        'cluster', '-d', dir.path, '--ssh-key=test-key', 'destroy', //
        '--ctrl-nodes=etcd001', '--target=$target', if (batch) '--batch',
      ];

  List<String> provision(String names, {bool batch = false}) => [
        'fleet', '-d', dir.path, '--ssh-key=test-key', 'provision', //
        '--node-names=$names', '--nixos-version=25.11', '--location=hel1',
        '--machine-type=cpx22', if (batch) '--batch',
      ];

  group('from a pipe', () {
    test('destroy lists the nodes and stops with a message that names --batch',
        () async {
      final (exitCode, output) =
          await runCliFromPipe(destroy('web001  web002'), input: 'y\n');
      expect(output, contains('web001 (192.0.2.2, Self-Hosting)'));
      expect(output, contains('web002 (192.0.2.3, Self-Hosting)'));
      expect(output, isNot(contains('etcd001')));
      expect(output, contains('Pass --batch'));
      expect(output, isNot(contains('[y/n]')));
      expect(output, isNot(contains('WARNING')));
      expect(exitCode, 1);
    }, timeout: _timeout);

    test('destroy with an unknown target stops before the question', () async {
      for (final args in [
        destroy('web001 web003', batch: true),
        destroy('web001 web003'),
        ['fleet', '-d', dir.path, '--ssh-key=test-key', 'destroy',
          '--batch', '--target=web001 web003'], //
      ]) {
        final (exitCode, output) = await runCliFromPipe(args);
        expect(output, contains('not found in servers.yaml: web003'));
        expect(output, isNot(contains('192.0.2.2')));
        expect(output, isNot(contains('Pass --batch')));
        expect(exitCode, 1);
      }
    }, timeout: _timeout);

    test('destroy --batch still lists, and a node that does not answer is a '
        'warning', () async {
      final (exitCode, output) =
          await runCliFromPipe(destroy('web001', batch: true));
      expect(output, contains('web001 (192.0.2.2, Self-Hosting)'));
      expect(output,
          contains('WARNING! web001 was not unregistered from etcd'));
      expect(output, contains('Not unregistered from the cluster: web001'));
      expect(output, isNot(contains('successfully')));
      expect(exitCode, 1);
    }, timeout: _timeout);

    test('provision lists the existing machines and names --batch', () async {
      final (exitCode, output) =
          await runCliFromPipe(provision('web001'), input: 'y\n');
      expect(output,
          contains('web001 (192.0.2.2, Self-Hosting): unknown system ('));
      expect(output, isNot(contains('web002')));
      expect(output, contains('Pass --batch'));
      expect(exitCode, 1);
    }, timeout: _timeout);

    test('provision --batch stops for a system that is not known', () async {
      final (exitCode, output) =
          await runCliFromPipe(provision('web001', batch: true));
      expect(output, contains('It is not known what these machines run'));
      expect(output, contains('web001 (192.0.2.2): unknown system ('));
      expect(output, isNot(contains('Converting to NixOS')));
      expect(exitCode, 1);
    }, timeout: _timeout);

    test('provision with a name that is not in servers.yaml stops', () async {
      final (exitCode, output) =
          await runCliFromPipe(provision('web001 web003', batch: true));
      expect(output, contains('not found in servers.yaml: web003'));
      expect(exitCode, 1);
    }, timeout: _timeout);

    test('ssh-key remove: the help, a missing name, and self-hosting',
        () async {
      final (_, help) = await runCliFromPipe(['ssh-key', 'remove', '--help']);
      expect(help, contains('Remove an SSH public key from the cloud'));

      final (noName, message) =
          await runCliFromPipe(['ssh-key', '-d', dir.path, 'remove']);
      expect(message, contains('ssh-key remove needs --name='));
      expect(noName, 1);

      // Nothing is removed, so nothing is asked.
      final (selfHosted, output) = await runCliFromPipe(
          ['ssh-key', '-d', dir.path, 'remove', '--name=test-key']);
      expect(output, contains('skipping cloud removal'));
      expect(selfHosted, 0);
    }, timeout: _timeout);
  });

  group('in a terminal', () {
    test('an answer other than y or yes stops', () async {
      for (final answer in ['n', '', 'yep']) {
        final terminal = await CliTerminal.run(destroy('web001'));
        await terminal.waitFor('[y/n] ');
        expect(terminal.output, contains('web001 (192.0.2.2, Self-Hosting)'));
        terminal.type('$answer\n');
        await terminal.expectEnd(exitCode: 1);
        expect(terminal.output, contains('Aborted'));
        expect(terminal.output, isNot(contains('WARNING')));
      }
    }, timeout: _timeout);

    test('yes goes on', () async {
      final terminal = await CliTerminal.run(destroy('web001'));
      await terminal.waitFor('[y/n] ');
      terminal.type('yes\n');
      await terminal.expectEnd(exitCode: 1);
      expect(terminal.output, isNot(contains('Aborted')));
      expect(terminal.output,
          contains('WARNING! web001 was not unregistered from etcd'));
    }, timeout: _timeout);
  }, skip: hasScript() ? false : 'script not on PATH');
}
