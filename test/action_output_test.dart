// What `action` prints: never the value of a variable or the command, with
// and without --debug (finding F-04 of
// docs/analysis/2026-12-22-security-architecture.md).
//
// The tests with a local `sshd` (as in ssh_exit_status_test.dart) are
// skipped when `ssh-keygen` or `sshd` cannot be found.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

const _value = 's3cret-value';
const _cmdSecret = 'cmd-s3cret';
const _cmd = 'create-user --password=$_cmdSecret';

/// Keeps what is written to stdout or stderr.
class _CapturedStdout implements Stdout {
  _CapturedStdout(this.captured);

  final StringBuffer captured;

  @override
  void write(Object? object) => captured.write(object);

  @override
  void writeln([Object? object = '']) => captured.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

/// Runs [body] and returns its result (or its error) and everything it
/// printed or wrote to stdout and stderr.
Future<(Object?, String)> _capture(Future<Object?> Function() body) async {
  final captured = StringBuffer();
  final result = await IOOverrides.runZoned(
    () => runZoned(
      () async {
        try {
          return await body();
        } catch (error) {
          return error;
        }
      },
      zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => captured.writeln(line)),
    ),
    stdout: () => _CapturedStdout(captured),
    stderr: () => _CapturedStdout(captured),
  );
  return (result, captured.toString());
}

void main() {
  group('actionEnvVarNames', () {
    test('gives the names only', () {
      expect(actionEnvVarNames(['TOKEN=$_value', 'DB_HOST=10.0.0.5', '_a1=']),
          ['TOKEN', 'DB_HOST', '_a1']);
      expect(actionEnvVarNames([]), isEmpty);
    });

    test('a value with "=" is not shown', () {
      expect(actionEnvVarNames(['TOKEN=abc=$_value==']), ['TOKEN']);
    });

    test('the rest of a value with a comma is not shown', () {
      expect(actionEnvVarNames('PASS=abc,$_value,x y=z'.split(',')),
          ['PASS', '(no name)', '(no name)']);
    });
  });

  group('runActionScriptOverSsh', () {
    late SshdKeyFileTestEnv env;
    late ClusterNode node;

    setUpAll(() async {
      env = await SshdKeyFileTestEnv.start();
      node = ClusterNode('local', '127.0.0.1', 1, 'test-key')
        ..username = env.user;
    });

    tearDownAll(() async => env.stop());

    /// Runs [script] (null: no script in the app module) as an action, and
    /// returns its result or error, and what was printed.
    Future<(Object?, String)> action(String? script, {required bool debug}) {
      final file =
          File(path.join(env.dir.path, 'app_modules', 'my-app', 'action.sh'));
      if (script == null) {
        if (file.existsSync()) file.deleteSync();
      } else {
        file
          ..createSync(recursive: true)
          ..writeAsStringSync(script);
      }
      return _capture(() => runActionScriptOverSsh(
            env.dir,
            [node],
            target: node,
            appModule: 'my-app',
            cmd: _cmd,
            envVars: ['TOKEN=$_value', 'DB_HOST=[%%local.ipv4%%]'],
            debug: debug,
            overlayNetwork: false,
            port: env.port,
            remoteScriptPath: path.join(env.dir.path, 'remote-action.sh'),
          ));
    }

    void expectNoSecret(String printed) {
      expect(printed, isNot(contains(_value)));
      expect(printed, isNot(contains(_cmdSecret)));
      expect(printed, isNot(contains('create-user')));
    }

    // Shows that the script got the variables and the command, without
    // printing them.
    const checkInput = 'test "\$TOKEN" = "$_value" && '
        'test "\$DB_HOST" = 127.0.0.1 && '
        'test "\$1 \$2" = "$_cmd" && echo got-all\n';

    for (final debug in [false, true]) {
      final mode = debug ? 'with debug' : 'without debug';

      test('$mode: a script that succeeds', () async {
        final (result, printed) = await action(checkInput, debug: debug);
        expect(result, isA<SshCommandResult>());
        expect((result as SshCommandResult).output, 'got-all\n');
        expect(result.exitStatus, 0);
        expectNoSecret(printed);
        if (debug) {
          expect(printed,
              contains('DEBUG: Script: app_modules/my-app/action.sh\n'));
          expect(printed, contains('DEBUG: Variables: TOKEN, DB_HOST\n'));
        } else {
          expect(printed.trim(), isEmpty);
        }
      });

      test('$mode: a script that fails', () async {
        final (result, printed) =
            await action('${checkInput}exit 3\n', debug: debug);
        expect(result, isA<SshCommandResult>());
        expect((result as SshCommandResult).exitStatus, 3);
        expect(result.output, 'got-all\n');
        expectNoSecret(printed);
      });

      test('$mode: an error names no value and no command', () async {
        final (error, printed) = await action(null, debug: debug);
        expect(error, isA<FileSystemException>());
        expectNoSecret('$error');
        expectNoSecret(printed);
      });
    }
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));
}
