// The exit status of a command on a machine: runCommandOverSshWithStatus,
// runActionScriptOverSsh and runOrThrow against a local `sshd` (as in
// ssh_login_key_file_test.dart), and runOnNodes, which needs no `sshd`.
//
// The tests with `sshd` are skipped when `ssh-keygen` or `sshd` cannot be
// found.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

const _timeout = Duration(seconds: 10);

void main() {
  group('against a local sshd', () {
    late SshdKeyFileTestEnv env;
    late ClusterNode node;

    setUpAll(() async {
      env = await SshdKeyFileTestEnv.start();
      node = ClusterNode('local', '127.0.0.1', 1, 'test-key')
        ..username = env.user;
    });

    tearDownAll(() async => env.stop());

    Future<SshCommandResult> run(String cmd) =>
        runCommandOverSshWithStatus(env.dir, node, cmd,
            port: env.port, connectTimeout: _timeout);

    group('runCommandOverSshWithStatus', () {
      test('a command that succeeds: exit status 0', () async {
        final result = await run('echo ok');
        expect(result.output, 'ok\n');
        expect(result.exitStatus, 0);
        expect(result.succeeded, isTrue);
      });

      test('a command that fails: its exit status, stdout and stderr',
          () async {
        final result = await run('echo out; echo err >&2; exit 3');
        // The two streams may arrive in any order.
        expect(result.output.trim().split('\n'),
            unorderedEquals(['out', 'err']));
        expect(result.exitStatus, 3);
        expect(result.succeeded, isFalse);
        expect(result.exitText, 'exit 3');
      });

      test('a command killed by a signal: no exit status, a failure',
          () async {
        final result = await run(r'kill -9 $$');
        expect(result.exitStatus, isNull);
        expect(result.succeeded, isFalse);
        expect(result.exitText, 'no exit status');
      });
    });

    test('runCommandOverSsh returns the output of a command that fails',
        () async {
      final output = await runCommandOverSsh(
          env.dir, node, 'echo out; exit 3',
          port: env.port, connectTimeout: _timeout);
      expect(output, 'out\n');
    });

    group('runOrThrow', () {
      Future<void> check(String cmd) async {
        final socket = await waitAndGetSshConnection(node, port: env.port);
        final sshClient =
            await getSshClient(env.dir, node, socket, timeout: _timeout);
        try {
          await runOrThrow(sshClient, cmd,
              nodeName: node.name, step: 'The test step');
        } finally {
          await closeSshQuietly(sshClient);
        }
      }

      test('does not throw when the command succeeds',
          () => expectLater(check('echo ok'), completes));

      test('names the step, the node, the exit status and the output', () {
        expect(
            check('echo why >&2; exit 4'),
            throwsA(isA<Exception>().having((e) => e.toString(), 'toString()',
                'Exception: The test step failed on local (exit 4):\nwhy')));
      });
    });

    group('runActionScriptOverSsh', () {
      /// Runs [script] as the action script of an app module.
      Future<SshCommandResult> action(String script,
          {String cmd = 'create', List<String> envVars = const ['NAME=value']}) {
        File(path.join(env.dir.path, 'app_modules', 'my-app', 'action.sh'))
          ..createSync(recursive: true)
          ..writeAsStringSync(script);
        return runActionScriptOverSsh(
          env.dir,
          [node],
          target: node,
          appModule: 'my-app',
          cmd: cmd,
          envVars: envVars,
          overlayNetwork: false,
          port: env.port,
          remoteParentDir: env.dir.path,
        );
      }

      // No folder of an action is left on the node.
      tearDown(() => expect(
          env.dir.listSync().map((e) => path.basename(e.path)),
          isNot(contains(startsWith('.nix-infra-action-')))));

      test('a script that succeeds: output, exit status 0', () async {
        final result = await action('echo "\$0 \$1 \$NAME"\n');
        expect(
            result.output,
            matches('^${RegExp.escape(env.dir.path)}'
                r'/\.nix-infra-action-[0-9a-f]{16}/action\.sh create value\n$'));
        expect(result.exitStatus, 0);
      });

      test('a script that fails: output, exit status', () async {
        final result = await action('echo out\nexit 2\n');
        expect(result.output, 'out\n');
        expect(result.exitStatus, 2);
      });

      test('no script: an error', () {
        final script =
            File(path.join(env.dir.path, 'app_modules', 'none', 'action.sh'));
        expect(script.existsSync(), isFalse);
        expect(
            runActionScriptOverSsh(env.dir, [node],
                target: node,
                appModule: 'none',
                cmd: '',
                envVars: [],
                overlayNetwork: false,
                port: env.port,
                remoteParentDir: env.dir.path),
            throwsA(isA<FileSystemException>()));
      });

      test('values and arguments reach the script unchanged', () async {
        const value = r'''a  b=c $HOME `id` $(id) "x" 'y' \ * ;#=''';
        final result = await action(
            r'''printf '[%s]\n' "$VALUE" "$EMPTY" "$ADDR" "$@"''',
            cmd: r'''one 'two  words' $HOME;id "it's" ''',
            envVars: [
              'VALUE=$value', 'EMPTY=', ' ADDR=[%%local.ipv4%%]', '' //
            ]);
        expect(result.output.trimRight().split('\n'), [
          '[$value]', '[]', '[127.0.0.1]', //
          '[one]', '[two  words]', r'[$HOME;id]', "[it's]",
        ]);
        expect(result.exitStatus, 0);
      });

      test('the variables are not in a command line and not left in a file',
          () async {
        final result = await action(r'''
dir=$(dirname "$0")
ls -ld "$dir" | cut -c1-10
[ -e "$dir/env" ] && echo env-file
case "$(ps -axww -o args=)" in
  *"$TOKEN"*) echo visible ;;
  *action.sh*) echo hidden ;;
esac
''', envVars: ['TOKEN=v4riable-value']);
        expect(result.output, 'drwx------\nhidden\n');
      });
    });
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));

  group('runOnNodes', () {
    final nodes = [
      for (final name in ['a', 'b', 'c'])
        ClusterNode(name, '127.0.0.1', 1, 'test-key'),
    ];

    /// Runs [body] and returns its result (or its error) and what it printed.
    Future<(Object?, String)> capture(Future<Object?> Function() body) async {
      final printed = <String>[];
      final result = await runZoned(() async {
        try {
          return await body();
        } catch (error) {
          return error;
        }
      },
          zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => printed.add(line)));
      return (result, printed.join('\n'));
    }

    test('every node succeeds: no failures, every output printed', () async {
      final (result, printed) = await capture(() => runOnNodes(
          nodes, (node) async => SshCommandResult('hi ${node.name}', 0)));
      expect(result, isEmpty);
      expect(printed, 'a: hi a\nb: hi b\nc: hi c');
    });

    test('names the failed nodes in order, and prints every output',
        () async {
      final (result, printed) = await capture(() => runOnNodes(nodes, (node) {
            // The first node fails last.
            return switch (node.name) {
              'a' => Future.delayed(const Duration(milliseconds: 50),
                  () => const SshCommandResult('late', 1)),
              'b' => Future.value(const SshCommandResult('fine', 0)),
              _ => Future.value(const SshCommandResult('killed', null)),
            };
          }));
      expect(result, ['a (exit 1)', 'c (no exit status)']);
      expect(printed.split('\n'),
          unorderedEquals(['a: late', 'b: fine', 'c: killed']));
    });

    test('an error of one node: the others finish, then it is rethrown',
        () async {
      final unreachable = Exception('Failed to connect to server "a"');
      final (result, printed) =
          await capture(() => runOnNodes(nodes, (node) async {
                if (node.name == 'a') throw unreachable;
                await Future<void>.delayed(const Duration(milliseconds: 50));
                return SshCommandResult(
                    'out ${node.name}', node.name == 'c' ? 5 : 0);
              }));
      expect(result, same(unreachable));
      expect(printed,
          'b: out b\nc: out c\n- ERROR! Command failed on: c (exit 5)');
    });
  });
}
