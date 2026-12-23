// The variables that the scripts of the dev MCP server get
// (bin/mcp_server/utils/script_environment.dart, docs/SECURITY.md "Test
// Scripts").
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../bin/mcp_server/utils/script_environment.dart';

void main() {
  test('a script gets the variables on the lists, and the added ones', () {
    expect(
        scriptProcessEnvironment({
          'TARGET': 'node1',
          'SSH_AUTH_SOCK': '/added.sock',
        }, parent: {
          'PATH': '/bin',
          'HOME': '/home/a',
          'LC_ALL': 'C',
          'NIX_INFRA': 'nix-infra',
          'NIX_SSL_CERT_FILE': '/cert',
          'SSH_AUTH_SOCK': '/parent.sock',
          'SSH_KEY': 'my-key',
          'WORK_DIR': 'x',
          'ENV': '.env',
          'MACHINE_TYPE': 'cpx22',
          'NO_TEARDOWN': '1',
          // Not on a list.
          'HCLOUD_TOKEN': 'secret',
          'SECRETS_PASS': 'secret',
          'SECRETS_PWD': 'secret',
          'CA_PASS': 'secret',
          'INTERMEDIATE_CA_PASS': 'secret',
          'AWS_SECRET_ACCESS_KEY': 'secret',
          'TARGET': 'node2',
          'PATHS': 'x',
          'MY_NIX_THING': 'x',
        }),
        {
          'PATH': '/bin',
          'HOME': '/home/a',
          'LC_ALL': 'C',
          'NIX_INFRA': 'nix-infra',
          'NIX_SSL_CERT_FILE': '/cert',
          'SSH_AUTH_SOCK': '/added.sock',
          'SSH_KEY': 'my-key',
          'WORK_DIR': 'x',
          'ENV': '.env',
          'MACHINE_TYPE': 'cpx22',
          'NO_TEARDOWN': '1',
          'TARGET': 'node1',
        });
  });

  group('--pass-env', () {
    const parent = {'A': '1', 'B_2': '', 'C': '3'};

    test('names variables; one that is not set is left out', () {
      expect(passedEnvironment(['--project-dir=x'], parent: parent), isEmpty);
      expect(
          passedEnvironment(['--pass-env=A,B_2,MISSING'], parent: parent),
          {'A': '1', 'B_2': ''});
      expect(
          passedEnvironment(['--pass-env=A', '--pass-env=C'], parent: parent),
          {'A': '1', 'C': '3'});
    });

    for (final value in const ['', 'A,', 'A, C', 'A=s3cret', '1A', 'A;C', '*']) {
      test('refuses "$value", without showing it', () {
        expect(
            () => passedEnvironment(['--pass-env=$value'], parent: parent),
            throwsA(isA<FormatException>().having((e) => e.message, 'message',
                allOf(contains('--pass-env='), isNot(contains('s3cret'))))));
      });
    }
  });

  test('the dev server passes them, and quotes the test name', () async {
    final dir = Directory.systemTemp.createTempSync('nix_infra_script_env_');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/servers.yaml').writeAsStringSync(
        'servers:\n  web-1:\n    ip: 192.0.2.1\n    ssh_key: ./ssh/web-1\n');
    const testName = 'a; touch x';
    Directory('${dir.path}/__test__/$testName').createSync(recursive: true);
    final script = File('${dir.path}/__test__/run-tests.sh')
      ..writeAsStringSync('#!/bin/sh\n'
          'echo "ARGS=\$*"\n'
          'echo "HIDDEN=\${TEST_HIDDEN:-none} TOKEN=\${HCLOUD_TOKEN:-none}"\n'
          'echo "PASSED=\${TEST_PASSED:-none} HOME=\${HOME:-none}"\n');
    expect((await Process.run('chmod', ['+x', script.path])).exitCode, 0);

    final process = await Process.start(
        Platform.resolvedExecutable,
        [
          'run', '--verbosity=error', 'bin/nix_infra_dev_mcp.dart', //
          '--project-dir=${dir.path}', '--pass-env=TEST_PASSED',
        ],
        environment: {
          for (final name in const ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'])
            name: ?Platform.environment[name],
          'SSH_KEY': 'test-key',
          'HCLOUD_TOKEN': 'test-token',
          'TEST_HIDDEN': 'hidden',
          'TEST_PASSED': 'passed',
        },
        includeParentEnvironment: false);
    final stderrText = StringBuffer();
    final stderrDone =
        process.stderr.transform(utf8.decoder).forEach(stderrText.write);
    final answers = StreamController<Map<String, dynamic>>.broadcast();
    final stdoutDone = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) => answers.add(jsonDecode(line)));

    var id = 0;
    Future<Map<String, dynamic>> request(
        String method, Map<String, dynamic> params) {
      final requestId = ++id;
      final answer = answers.stream.firstWhere((m) => m['id'] == requestId);
      process.stdin.writeln(jsonEncode({
        'jsonrpc': '2.0', 'id': requestId, 'method': method, //
        'params': params,
      }));
      return answer.timeout(const Duration(seconds: 90),
          onTimeout: () => fail('No answer to $method: $stderrText'));
    }

    Future<Map<String, dynamic>> call(
        String tool, Map<String, dynamic> arguments) async {
      final answer = await request(
          'tools/call', {'name': tool, 'arguments': arguments});
      return jsonDecode(answer['result']['content'][0]['text']);
    }

    try {
      await request('initialize', {
        'protocolVersion': '2024-11-05',
        'capabilities': <String, dynamic>{},
        'clientInfo': {'name': 'nix-infra-test', 'version': '0.0.0'},
      });
      process.stdin
          .writeln('{"jsonrpc":"2.0","method":"notifications/initialized"}');

      for (final (tool, arguments, scriptArguments) in const [
        ('test-runner', {'operation': 'run', 'test-name': testName},
            'run $testName'),
        ('test-environment', {'operation': 'status'}, 'status'),
      ]) {
        final sessionId = (await call(tool, arguments))['session_id'];
        Map<String, dynamic> output;
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        do {
          if (DateTime.now().isAfter(deadline)) fail('$tool does not end');
          await Future<void>.delayed(const Duration(milliseconds: 50));
          output = await call(
              tool, {'operation': 'get_output', 'session_id': sessionId});
        } while (output['is_complete'] != true);
        expect(
            output['output'],
            'ARGS=$scriptArguments\n'
            'HIDDEN=none TOKEN=none\n'
            'PASSED=passed HOME=${Platform.environment['HOME'] ?? 'none'}\n',
            reason: tool);
      }
      expect(File('${dir.path}/x').existsSync(), isFalse);
    } finally {
      process.kill();
      await process.exitCode;
      await Future.wait([stdoutDone, stderrDone]);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
