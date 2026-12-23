// The real CLI as a process, in a pseudo terminal or with a pipe as stdin.
//
// The terminal is made by the program `script`: skip the tests that need it
// when hasScript() is false.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

const _cli = 'bin/nix_infra.dart';

/// Only what `dart` needs, so SECRETS_PASS and CA_PASS of the developer's
/// shell do not leak in.
final _environment = {
  for (final name in const ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'])
    if (Platform.environment[name] != null) name: Platform.environment[name]!,
};

bool hasScript() => (_environment['PATH'] ?? '')
    .split(':')
    .any((dir) => dir.isNotEmpty && File('$dir/script').existsSync());

String _quote(String word) => "'${word.replaceAll("'", r"'\''")}'";

/// Runs the CLI with [input] as its whole stdin, which is not a terminal.
/// Returns the exit code, and stdout followed by stderr.
Future<(int, String)> runCliFromPipe(List<String> args,
    {String input = ''}) async {
  final process = await Process.start(
      Platform.resolvedExecutable, [_cli, ...args],
      environment: _environment, includeParentEnvironment: false);
  final output = process.stdout.transform(utf8.decoder).join();
  final errors = process.stderr.transform(utf8.decoder).join();
  // The CLI may end before it reads the input.
  unawaited(process.stdin.done.then((_) {}, onError: (_) {}));
  process.stdin.write(input);
  await process.stdin.close().then((_) {}, onError: (_) {});
  return (await process.exitCode, '${await output}${await errors}');
}

/// The CLI in a pseudo terminal. After it ends, the shell in the terminal
/// writes `exit=<code>` and the settings of the terminal (`stty -a`).
class CliTerminal {
  CliTerminal._(this._process) {
    _process.stdout.transform(utf8.decoder).listen(_output.write);
    _process.stderr.transform(utf8.decoder).listen(_output.write);
  }

  final Process _process;
  final _output = StringBuffer();

  static Future<CliTerminal> run(List<String> args) async {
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
    return CliTerminal._(process);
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
