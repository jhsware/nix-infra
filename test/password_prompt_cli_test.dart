// The password prompts of the real CLI (readPassword and readNewPassword in
// bin/commands/utils.dart): in a terminal the password is not shown and the
// echo mode is restored, from a pipe one line is read (finding F-10 of
// docs/analysis/2026-12-22-security-architecture.md).
//
// The terminal is a pseudo terminal made by the program `script`. The tests
// that need it are skipped when it cannot be found.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/secret_codec.dart';
import 'package:nix_infra/secrets.dart';
import 'package:test/test.dart';

const _timeout = Timeout(Duration(minutes: 3));
const _cli = 'bin/nix_infra.dart';

/// Only what `dart` needs, so SECRETS_PASS and CA_PASS of the developer's
/// shell do not leak in.
final _environment = {
  for (final name in const ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'])
    if (Platform.environment[name] != null) name: Platform.environment[name]!,
};

bool _hasScript() => (_environment['PATH'] ?? '')
    .split(':')
    .any((dir) => dir.isNotEmpty && File('$dir/script').existsSync());

String _quote(String word) => "'${word.replaceAll("'", r"'\''")}'";

/// The CLI in a pseudo terminal. After it ends, the shell in the terminal
/// writes `exit=<code>` and the settings of the terminal (`stty -a`).
class _Terminal {
  _Terminal._(this._process) {
    _process.stdout.transform(utf8.decoder).listen(_output.write);
    _process.stderr.transform(utf8.decoder).listen(_output.write);
  }

  final Process _process;
  final _output = StringBuffer();

  static Future<_Terminal> run(List<String> args) async {
    final cli = [Platform.resolvedExecutable, _cli, ...args].map(_quote);
    // The trap keeps the shell alive on Ctrl-C; the CLI does not inherit it.
    final command =
        'trap : INT; ${cli.join(' ')}; echo "exit=\$?"; stty -a; echo end=1';
    final process = await Process.start(
      'script',
      Platform.isMacOS
          ? ['-q', '/dev/null', 'sh', '-c', command]
          : ['-q', '-e', '-c', 'sh -c ${_quote(command)}', '/dev/null'],
      environment: _environment,
      includeParentEnvironment: false,
    );
    addTearDown(process.kill);
    return _Terminal._(process);
  }

  /// Everything that the terminal showed.
  String get output => _output.toString();

  /// Waits until [text] was shown [times] times.
  Future<void> waitFor(String text, {int times = 1}) async {
    final deadline = DateTime.now().add(const Duration(minutes: 2));
    while (text.allMatches(output).length < times) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('"$text" was not shown $times times:\n$output');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  void type(String keys) => _process.stdin.write(keys);

  /// Types Ctrl-C, after the time that the watcher of the CLI needs to start.
  Future<void> typeCtrlC() async {
    await Future<void>.delayed(const Duration(seconds: 1));
    type('\x03');
  }

  /// Waits for the end, and checks the exit code and that the echo is on.
  Future<void> expectEnd({required int exitCode}) async {
    await waitFor('end=1');
    expect(output, contains('exit=$exitCode'));
    final settings = output.substring(output.lastIndexOf('exit='));
    expect(settings, matches(RegExp(r'\secho\s')), reason: 'echo is on');
    expect(settings, isNot(matches(RegExp(r'\s-echo\s'))));
  }
}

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
      final terminal = await _Terminal.run(secrets(['read', '--name=x']));
      await terminal.waitFor(prompt);
      terminal.type('$key\n');
      await terminal.expectEnd(exitCode: 0);
      expect(terminal.output, contains('the-value'));
      expect(terminal.output, isNot(contains(key)));
      expect(terminal.output, isNot(contains('Repeat')));
    }, timeout: _timeout);

    test('Ctrl-C ends the command with 130 and restores the echo', () async {
      await saveSecret(dir, key, 'x', 'the-value');
      final terminal = await _Terminal.run(secrets(['read', '--name=x']));
      await terminal.waitFor(prompt);
      terminal.type('half-a-password');
      await terminal.typeCtrlC();
      await terminal.expectEnd(exitCode: 130);
      expect(terminal.output, isNot(contains('half-a-password')));
      expect(terminal.output, isNot(contains('the-value')));
    }, timeout: _timeout);

    test('an empty password is an error and restores the echo', () async {
      await saveSecret(dir, key, 'x', 'the-value');
      final terminal = await _Terminal.run(secrets(['read', '--name=x']));
      await terminal.waitFor(prompt);
      terminal.type('\n');
      await terminal.expectEnd(exitCode: 2);
      expect(terminal.output,
          contains('ERROR! secrets password cannot be null or empty'));
    }, timeout: _timeout);

    test('the password of the first secret is asked twice', () async {
      final file = File('${dir.path}/value.txt')..writeAsStringSync('v1');
      final terminal = await _Terminal.run(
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
      final terminal = await _Terminal.run(['init', '-d', dir.path]);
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
  }, skip: _hasScript() ? false : 'script not on PATH');

  group('from a pipe', () {
    Future<(int, String)> run(List<String> args, String input) async {
      final process = await Process.start(
          Platform.resolvedExecutable, [_cli, ...args],
          environment: _environment, includeParentEnvironment: false);
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.transform(utf8.decoder).join();
      process.stdin.write(input);
      await process.stdin.close();
      return (await process.exitCode, '${await output}${await errors}');
    }

    test('an existing password is one line', () async {
      await saveSecret(dir, key, 'x', 'the-value');
      final (exitCode, output) =
          await run(secrets(['read', '--name=x']), '$key\n');
      expect(output, '${prompt}the-value');
      expect(exitCode, 0);
    }, timeout: _timeout);

    test('a new password is not asked twice', () async {
      final file = File('${dir.path}/value.txt')..writeAsStringSync('v1');
      final (exitCode, output) = await run(
          secrets(['store', '--name=x', '--secret-file=${file.path}']),
          '$key\n');
      expect(exitCode, 0, reason: output);
      expect(output, isNot(contains('Repeat')));
      expect(await readSecret(dir, key, 'x'), 'v1');
    }, timeout: _timeout);
  });
}
