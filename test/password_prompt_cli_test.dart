// The password prompts of the real CLI (readPassword and readNewPassword in
// bin/commands/utils.dart): in a terminal the password is not shown and the
// echo mode is restored, from a pipe one line is read (finding F-10 of
// docs/analysis/2026-12-22-security-architecture.md).
//
// The tests that need a terminal are skipped without the program `script`.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/secret_codec.dart';
import 'package:nix_infra/secrets.dart';
import 'package:test/test.dart';

import 'support/cli_process.dart';

const _timeout = Timeout(Duration(minutes: 3));
void main() {
  const prompt = 'Enter secrets password: ';
  late Directory dir;
  late String key;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('nix_infra_prompt_');
    key = generateFilesKey();
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  List<String> secrets(List<String> args) => ['secrets', '-d', dir.path, ...args];

  group('in a terminal', () {
    test('an existing password is asked once and not shown', () async {
      await saveSecret(dir, key, 'x', 'the-value');
      final terminal = await CliTerminal.run(secrets(['read', '--name=x']));
      await terminal.waitFor(prompt);
      terminal.type('$key\n');
      await terminal.expectEnd(exitCode: 0);
      expect(terminal.output, contains('the-value'));
      expect(terminal.output, isNot(contains(key)));
      expect(terminal.output, isNot(contains('Repeat')));
    }, timeout: _timeout);

    test('Ctrl-C ends the command with 130 and restores the echo', () async {
      await saveSecret(dir, key, 'x', 'the-value');
      final terminal = await CliTerminal.run(secrets(['read', '--name=x']));
      await terminal.waitFor(prompt);
      terminal.type('half-a-password');
      await terminal.typeCtrlC();
      await terminal.expectEnd(exitCode: 130);
      expect(terminal.output, isNot(contains('half-a-password')));
      expect(terminal.output, isNot(contains('the-value')));
    }, timeout: _timeout);

    test('an empty password is an error and restores the echo', () async {
      await saveSecret(dir, key, 'x', 'the-value');
      final terminal = await CliTerminal.run(secrets(['read', '--name=x']));
      await terminal.waitFor(prompt);
      terminal.type('\n');
      await terminal.expectEnd(exitCode: 2);
      expect(terminal.output,
          contains('ERROR! secrets password cannot be null or empty'));
    }, timeout: _timeout);

    test('the password of the first secret is asked twice', () async {
      final file = File('${dir.path}/value.txt')..writeAsStringSync('v1');
      final terminal = await CliTerminal.run(
          secrets(['store', '--name=x', '--secret-file=${file.path}']));
      const repeat = 'Repeat secrets password: ';
      await terminal.waitFor(prompt);
      terminal.type('$key\n');
      await terminal.waitFor(repeat);
      terminal.type('a-typing-error\n');
      await terminal.waitFor('The passwords are not the same, try again');
      await terminal.waitFor(prompt, times: 2);
      terminal.type('$key\n');
      await terminal.waitFor(repeat, times: 2);
      terminal.type('$key\n');
      await terminal.expectEnd(exitCode: 0);
      expect(terminal.output, isNot(contains(key)));
      expect(terminal.output, isNot(contains('a-typing-error')));
      expect(await readSecret(dir, key, 'x'), 'v1');
    }, timeout: _timeout);

    test('init asks for a new CA password twice', () async {
      final terminal = await CliTerminal.run(['init', '-d', dir.path]);
      await terminal.waitFor('[y/n] ');
      terminal.type('y\n');
      await terminal.waitFor('Enter CA root password: ');
      terminal.type('ca-root-pass\n');
      await terminal.waitFor('Repeat CA root password: ');
      terminal.type('ca-root-pass\n');
      await terminal.waitFor('Enter CA Intermediate password: ');
      // Two prompts were done before: their watchers must not be in the way.
      await terminal.typeCtrlC();
      await terminal.expectEnd(exitCode: 130);
      expect(terminal.output, isNot(contains('ca-root-pass')));
      expect(dir.listSync(), isEmpty);
    }, timeout: _timeout);
  }, skip: hasScript() ? false : 'script not on PATH');

  group('from a pipe', () {
    test('an existing password is one line', () async {
      await saveSecret(dir, key, 'x', 'the-value');
      final (exitCode, output) =
          await runCliFromPipe(secrets(['read', '--name=x']), input: '$key\n');
      expect(output, '${prompt}the-value');
      expect(exitCode, 0);
    }, timeout: _timeout);

    test('a new password is not asked twice', () async {
      final file = File('${dir.path}/value.txt')..writeAsStringSync('v1');
      final (exitCode, output) = await runCliFromPipe(
          secrets(['store', '--name=x', '--secret-file=${file.path}']),
          input: '$key\n');
      expect(exitCode, 0, reason: output);
      expect(output, isNot(contains('Repeat')));
      expect(await readSecret(dir, key, 'x'), 'v1');
    }, timeout: _timeout);
  });
}
