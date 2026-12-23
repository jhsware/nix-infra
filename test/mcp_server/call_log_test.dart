// The line that the MCP servers write for each tool call.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:test/test.dart';

import '../../bin/mcp_server/file_upload.dart';
import '../../bin/mcp_server/filesystem.dart';
import '../../bin/mcp_server/nix_prefetch_url.dart';
import '../../bin/mcp_server/remote_command.dart';
import '../../bin/mcp_server/system_stats.dart';
import '../../bin/mcp_server/test_environment.dart';
import '../../bin/mcp_server/test_runner.dart';
import '../../bin/mcp_server/utils/call_log.dart';
import '../../bin/mcp_server/utils/shared.dart';

class _NoNodes implements InfrastructureProvider {
  @override
  Future<Iterable<Never>> noSuchMethod(Invocation invocation) =>
      throw StateError('No machine is looked up in this test');
}

void main() {
  late List<String> lines;
  late CallLog log;

  setUp(() {
    lines = [];
    log = CallLog('a-server', [lines.add],
        now: () => DateTime.parse('2026-12-23T10:00:00+01:00'));
  });

  Map<String, dynamic> onlyLine() =>
      jsonDecode(lines.single) as Map<String, dynamic>;

  group('a line', () {
    test('holds the fields of the call, in this order', () async {
      final result = await log.wrap('a-tool', ({args, extra}) async {
        return callToolText('the answer');
      })(args: {'target': 'web-1', 'operation': 'health'});

      expect((result.content.single as TextContent).text, 'the answer');
      final fields = onlyLine();
      expect(fields.keys, [
        'time', 'server', 'tool', 'target', 'operation', 'outcome', 'ms', //
      ]);
      expect(fields.remove('ms'), isNonNegative);
      expect(fields, {
        'time': '2026-12-23T09:00:00.000Z',
        'server': 'a-server',
        'tool': 'a-tool',
        'target': 'web-1',
        'operation': 'health',
        'outcome': 'ok',
      });
    });

    test('is written once the call has ended', () async {
      final end = Completer<void>();
      final call = log.wrap('a-tool', ({args, extra}) async {
        await end.future;
        return callToolText('');
      })();
      await pumpEventQueue();
      expect(lines, isEmpty);
      end.complete();
      await call;
      expect(onlyLine(), containsPair('target', null));
      expect(onlyLine(), containsPair('operation', null));
    });

    test('has no other argument and no part of the answer', () async {
      await log.wrap('a-tool', ({args, extra}) => callToolText('s3cret'))(
          args: {
            for (final name in const [
              'command', 'content', 'pattern', 'path', 'url', 'query', //
              'options', 'test-name', 'local_path', 'remote_path',
            ])
              name: 's3cret',
          });
      expect(lines.single, isNot(contains('s3cret')));
    });

    test('has no text of an exception, and the exception goes on', () async {
      final call = log.wrap(
          'a-tool', ({args, extra}) async => throw StateError('s3cret'));
      await expectLater(() async => await call(args: {}), throwsStateError);
      expect(onlyLine(), containsPair('outcome', 'error'));
      expect(lines.single, isNot(contains('s3cret')));
    });

    test('stays one line of ASCII, whatever the caller sends', () async {
      const target = 'web-1"}\n{"tool":"forged"\r\x1b[2J\u0085\u2028\u202eé😀';
      await log.wrap('a-tool', ({args, extra}) => callToolText(''))(
          args: {'target': target});
      expect(lines.single, matches(RegExp(r'^[\x20-\x7e]+$')));
      expect(onlyLine(), containsPair('target', target));
      expect(onlyLine(), containsPair('tool', 'a-tool'));
    });

    test('holds at most 200 characters of an argument', () async {
      await log.wrap('a-tool', ({args, extra}) => callToolText(''))(
          args: {'target': '😀' * 201, 'operation': 'x' * 100000});
      expect(onlyLine(), containsPair('target', '😀' * 200));
      expect(onlyLine(), containsPair('operation', 'x' * 200));
    });

    test('names an argument that is not a text, without its value', () async {
      await log.wrap('a-tool', ({args, extra}) => callToolText(''))(args: {
        'target': ['s3cret'],
        'operation': {'a': 's3cret'},
      });
      expect(onlyLine(), containsPair('target', '(not a text)'));
      expect(onlyLine(), containsPair('operation', '(not a text)'));
    });
  });

  group('the outcome', () {
    Future<Object?> outcomeOf(
        FutureOr<CallToolResult> Function() callback) async {
      lines.clear();
      await log.wrap('a-tool', ({args, extra}) => callback())();
      return onlyLine()['outcome'];
    }

    test('is error for isError, and for a noted error', () async {
      expect(
          await outcomeOf(() => CallToolResult.fromContent(
              content: const [TextContent(text: '')], isError: true)),
          'error');
      expect(await outcomeOf(() => callToolProblem('')), 'error');
    });

    test('is refused when a part of the call was refused', () async {
      expect(await outcomeOf(() => callToolRefusal('')), 'refused');
      expect(
          await outcomeOf(() {
            reportRefusal();
            reportError();
            return callToolText('');
          }),
          'refused');
      expect(
          await outcomeOf(() async {
            reportError();
            await Future<void>.delayed(Duration.zero);
            reportRefusal();
            return callToolText('');
          }),
          'refused');
    });

    test('belongs to its own call when two run at a time', () async {
      final both = Completer<void>();
      final first = log.wrap('refused-tool', ({args, extra}) async {
        await both.future;
        return callToolRefusal('');
      })();
      final second = log.wrap('ok-tool', ({args, extra}) async {
        both.complete();
        await first;
        return callToolText('');
      })();
      await second;
      expect([
        for (final line in lines)
          ((jsonDecode(line) as Map)['tool'], (jsonDecode(line) as Map)['outcome'])
      ], [
        ('refused-tool', 'refused'),
        ('ok-tool', 'ok'),
      ]);
    });

    test('can be reported outside of a call', () {
      reportRefusal();
      reportError();
      expect(lines, isEmpty);
    });
  });

  group('the tools report', () {
    late Directory dir;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nix_infra_call_log_');
      Directory('${dir.path}/nodes').createSync();
      Directory('${dir.path}/__test__/a-test').createSync(recursive: true);
      File('${dir.path}/nodes/web-1.nix').writeAsStringSync('{ }');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<Object?> outcomeOf(
        ToolCallback callback, Map<String, dynamic> args) async {
      lines.clear();
      try {
        await log.wrap('a-tool', callback)(args: args);
      } catch (_) {}
      return onlyLine()['outcome'];
    }

    test('remote-command', () async {
      final tool = RemoteCommand(
          workingDir: dir, sshKeyName: 'k', provider: _NoNodes());
      expect(
          await outcomeOf(
              tool.callback, {'target': 'web-1', 'command': 'rm -rf /'}),
          'refused');
      expect(
          await outcomeOf(
              tool.callback, {'target': 'web-1', 'command': 'uptime'}),
          'error');
    });

    test('system-stats', () async {
      final tool =
          SystemStats(workingDir: dir, sshKeyName: 'k', provider: _NoNodes());
      expect(
          await outcomeOf(
              tool.callback, {'target': 'web-1', 'operation': 'reboot'}),
          'refused');
      expect(await outcomeOf(tool.callback, {}), 'error');
    });

    test('file-upload', () async {
      final tool =
          FileUpload(workingDir: dir, sshKeyName: 'k', provider: _NoNodes());
      for (final (local, remote, outcome) in const [
        ('../x', null, 'refused'),
        ('.env', null, 'refused'),
        ('nodes', '/etc', 'refused'),
        ('missing', null, 'error'),
        ('nodes', null, 'error'), // The machine cannot be looked up.
      ]) {
        expect(
            await outcomeOf(tool.callback, {
              'target': 'web-1',
              'local_path': local,
              'remote_path': remote,
            }),
            outcome,
            reason: '$local, $remote');
      }
    });

    test('configuration-files', () async {
      final tool = FileSystem(
          workingDir: dir,
          sshKeyName: 'k',
          provider: _NoNodes(),
          allowedPaths: ['${dir.path}/nodes']);
      for (final (args, outcome) in const [
        ({'operation': 'read-file', 'path': 'nodes/web-1.nix'}, 'ok'),
        ({'operation': 'read-file', 'path': 'nodes/web-2.nix'}, 'error'),
        ({'operation': 'read-file', 'path': '.env'}, 'refused'),
        ({'operation': 'read-files', 'path': 'nodes/web-1.nix,ca/x'}, 'refused'),
        ({'operation': 'list-content', 'path': 'nodes'}, 'ok'),
        ({'operation': 'list-content', 'path': 'nodes/x'}, 'error'),
        ({'operation': 'list-content', 'path': '/etc'}, 'refused'),
        (
          {'operation': 'search-text', 'path': 'nodes', 'pattern': 'x'},
          'ok'
        ),
        (
          {'operation': 'search-text', 'path': '..', 'pattern': 'x'},
          'refused'
        ),
        ({'operation': 'search-text', 'path': 'nodes'}, 'error'),
        ({'operation': 'delete'}, 'error'),
      ]) {
        expect(await outcomeOf(tool.callback, args), outcome, reason: '$args');
      }
    });

    test('test-runner and test-environment', () async {
      final runner =
          TestRunner(workingDir: dir, sshKeyName: 'k', provider: _NoNodes());
      for (final (args, outcome) in const [
        ({'operation': 'run'}, 'error'),
        ({'operation': 'run', 'test-name': 'missing'}, 'error'),
        ({'operation': 'run', 'test-name': '../x'}, 'refused'),
        (
          {'operation': 'run', 'test-name': 'a-test', 'target': 'a b'},
          'refused'
        ),
        ({'operation': 'get_output', 'session_id': 'x'}, 'error'),
        ({'operation': 'list_sessions'}, 'ok'),
      ]) {
        expect(await outcomeOf(runner.callback, args), outcome,
            reason: '$args');
      }

      final environment = TestEnvironment(
          workingDir: dir, sshKeyName: 'k', provider: _NoNodes());
      for (final (args, outcome) in const [
        ({'operation': 'create'}, 'error'), // There is no run-tests.sh.
        ({'operation': 'create', 'target': 'a b'}, 'refused'),
        ({'operation': 'destroy', 'target': 'web-1'}, 'refused'),
        ({'operation': 'cancel'}, 'error'),
      ]) {
        expect(await outcomeOf(environment.callback, args), outcome,
            reason: '$args');
      }
    });

    test('nix-prefetch-url', () async {
      final tool = NixPrefetchUrl(
          workingDir: dir, sshKeyName: 'k', provider: _NoNodes());
      expect(await outcomeOf(tool.callback, {'operation': 'hash'}), 'error');
      expect(
          await outcomeOf(tool.callback, {
            'operation': 'convert',
            'hash': '00' * 32,
            'from_format': 'hex',
          }),
          'ok');
    });
  });

  group('--call-log', () {
    late Directory dir;
    late File file;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nix_infra_call_log_');
      file = File('${dir.path}/it\'s a "log"; \$(x).jsonl');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    int modeOf(File file) => file.statSync().mode & 0x1ff;

    Future<void> call(CallLog log, String tool) async =>
        await log.wrap(tool, ({args, extra}) => callToolText(''))();

    List<Object?> toolsIn(File file) => [
          for (final line in file.readAsLinesSync())
            (jsonDecode(line) as Map)['tool'],
        ];

    test('makes the file with the mode 0600', () async {
      final log = callLogOf('s', ['--call-log=${file.path}']);
      expect(modeOf(file), 0x180);
      await call(log, 'one');
      await call(log, 'two');
      expect(toolsIn(file), ['one', 'two']);
      expect(modeOf(file), 0x180);
    });

    test('keeps the lines of a file and makes its mode 0600', () async {
      file.writeAsStringSync('{"tool":"before"}\n');
      Process.runSync('chmod', ['644', file.path]);
      await call(callLogOf('s', ['--call-log=${file.path}']), 'after');
      expect(toolsIn(file), ['before', 'after']);
      expect(modeOf(file), 0x180);
    });

    test('two servers can write to one file', () async {
      final a = callLogOf('a', ['--call-log=${file.path}']);
      final b = callLogOf('b', ['--call-log=${file.path}']);
      await call(a, 'one');
      await call(b, 'two');
      await call(a, 'three');
      expect(toolsIn(file), ['one', 'two', 'three']);
    });

    test('refuses a file that cannot be opened', () {
      for (final path in [
        '',
        dir.path,
        '${dir.path}/missing/log',
        '/dev/null',
        '${dir.path}/a\nb',
      ]) {
        expect(
            () => callLogOf('s', ['--call-log=$path']),
            throwsA(isA<FormatException>().having((e) => e.message, 'message',
                allOf(startsWith('--call-log='), isNot(contains('\n'))))),
            reason: path);
      }
    });

    test('that cannot be opened stops the server at the start', () async {
      final result = await Process.run(Platform.resolvedExecutable, [
        'run', '--verbosity=error', 'bin/nix_infra_machine_mcp.dart', //
        '--project-dir=${dir.path}',
        '--call-log=${dir.path}/missing/log',
      ]);
      expect(result.exitCode, 2);
      expect(result.stdout, '');
      expect(result.stderr, startsWith('ERROR! --call-log='));
      expect(result.stderr, contains('No such file or directory'));
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  test('the servers log the calls of every tool, under its name', () {
    for (final server in const ['machine', 'cluster', 'dev']) {
      final source = File('bin/nix_infra_${server}_mcp.dart')
          .readAsLinesSync()
          .where((line) => !line.trimLeft().startsWith('//'))
          .join('\n');
      final names = RegExp(r'server\.tool\(\s*"([^"]+)"')
          .allMatches(source)
          .map((m) => m[1])
          .toList();
      final callbacks =
          RegExp(r'callback: (.*),').allMatches(source).map((m) => m[1]!);
      expect(names, isNotEmpty);
      expect(callbacks, [
        for (final name in names) startsWith('callLog.wrap("$name", '),
      ]);
      expect(source, contains('callLogOrExit("nix-infra-$server-mcp", '));
    }
  });
}
