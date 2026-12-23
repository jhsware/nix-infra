// The time limit and the output limit of runCommandOverSsh (the MCP tools
// pass both), against a local `sshd` as in ssh_exit_status_test.dart.
//
// Skipped when `ssh-keygen`, `sshd` or GNU `timeout` cannot be found (macOS
// has no `timeout` of its own; coreutils of Nix or Homebrew has one).
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

const _connectTimeout = Duration(seconds: 10);

final _timeoutTool = findSshTool('timeout') ?? findSshTool('gtimeout');

Object _skip() => _timeoutTool == null
    ? 'timeout not on PATH'
    : sshTestEnvSkip(SshdKeyFileTestEnv.tools);

void main() {
  group('against a local sshd', () {
    late Directory tools;
    late SshdKeyFileTestEnv env;
    late ClusterNode node;

    setUpAll(() async {
      tools = Directory.systemTemp.createTempSync('nix_infra_tools_');
      Link(path.join(tools.path, 'timeout')).createSync(_timeoutTool!);
      env = await SshdKeyFileTestEnv.start(
          commandPath: '${tools.path}:/usr/bin:/bin:/usr/sbin:/sbin');
      node = ClusterNode('local', '127.0.0.1', 1, 'test-key')
        ..username = env.user;
    });

    tearDownAll(() async {
      await env.stop();
      tools.deleteSync(recursive: true);
    });

    Future<SshCommandResult> run(String cmd,
            {int? seconds = 30, int? bytes = 1024 * 1024}) =>
        runCommandOverSshWithStatus(env.dir, node, cmd,
            port: env.port,
            connectTimeout: _connectTimeout,
            runTimeout: seconds == null ? null : Duration(seconds: seconds),
            maxOutputBytes: bytes);

    /// Waits until no process of [pidFile] (one id per line) exists.
    Future<void> expectGone(File pidFile) async {
      final pids = pidFile.readAsLinesSync();
      expect(pids, isNotEmpty);
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      for (final pid in pids) {
        while ((await Process.run('/bin/kill', ['-0', pid])).exitCode == 0) {
          if (DateTime.now().isAfter(deadline)) fail('$pid still runs');
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    }

    test('a command within the limits: output and exit status as before',
        () async {
      final result = await run('echo out; echo err >&2; exit 3');
      expect(result.output.trim().split('\n'),
          unorderedEquals(['out', 'err']));
      expect(result.exitStatus, 3);
    });

    test('quotes, line breaks and a pipe reach the shell unchanged', () async {
      final result =
          await run("export A='it'\\''s'\nprintf '%s\\n' \"\$A\" b | tail -n 2");
      expect(result.output, "it's\nb\n");
      expect(result.exitStatus, 0);
    });

    test('the command gets no input', () async {
      final result = await run('cat; echo end', seconds: 5);
      expect(result.output, 'end\n');
    });

    test('the time limit ends the command and its children', () async {
      final pidFile = File(path.join(env.dir.path, 'time.pid'));
      final clock = Stopwatch()..start();
      final result = await run(
          'echo start; sleep 40 & echo \$! \$\$ | tr " " "\\n" '
          '> ${pidFile.path}; wait; echo late',
          seconds: 1);
      // With room for a slow login: the command itself would take 40 s.
      expect(clock.elapsed, lessThan(const Duration(seconds: 20)));
      expect(result.output, 'start\n[nix-infra: stopped after 1 s]\n');
      expect(result.succeeded, isFalse);
      await expectGone(pidFile);
    });

    test('a command that ignores the first signal is killed', () async {
      final pidFile = File(path.join(env.dir.path, 'ignore.pid'));
      final result = await run(
          'trap "" TERM; echo \$\$ > ${pidFile.path}; '
          'while :; do sleep 1; done',
          seconds: 1);
      expect(result.output, endsWith('[nix-infra: stopped after 1 s]\n'));
      expect(result.succeeded, isFalse);
      await expectGone(pidFile);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('the output limit cuts the output and ends the command', () async {
      final pidFile = File(path.join(env.dir.path, 'output.pid'));
      final clock = Stopwatch()..start();
      final result = await run(
          'echo \$\$ > ${pidFile.path}; exec yes', bytes: 1000);
      expect(clock.elapsed, lessThan(const Duration(seconds: 15)));
      expect(result.output,
          '${'y\n' * 500}[nix-infra: output cut at 1000 bytes]\n');
      expect(result.succeeded, isFalse);
      await expectGone(pidFile);
    });

    test('output of exactly the limit is not cut', () async {
      final result = await run('printf 12345', bytes: 5);
      expect(result.output, '12345');
      expect(result.exitStatus, 0);
      final cut = await run('printf 123456', bytes: 5);
      expect(cut.output, '12345\n[nix-infra: output cut at 5 bytes]\n');
    });

    test('stderr counts as output', () async {
      final result = await run('exec yes >&2', bytes: 100);
      expect(result.output, contains('output cut at 100 bytes'));
    });

    test('runCommandOverSsh passes the limits on', () async {
      final output = await runCommandOverSsh(env.dir, node, 'printf 123456',
          port: env.port, connectTimeout: _connectTimeout, maxOutputBytes: 5);
      expect(output, '12345\n[nix-infra: output cut at 5 bytes]\n');
    });

    test('without limits all output is returned', () async {
      final result =
          await run('head -c 2000000 /dev/zero | tr "\\0" x',
              seconds: null, bytes: null);
      expect(result.output, hasLength(2000000));
      expect(result.exitStatus, 0);
    });
  }, skip: _skip());
}
