// Only the protocol reaches the stdout of an MCP server: a client cannot read
// past another line there.
//
// The test with a server is skipped when `ssh-keygen` cannot be found.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../bin/mcp_server/utils/stdio_server.dart';
import '../support/ssh_test_env.dart' show findSshTool;

void main() {
  test('in runMcpServer, stdout is stderr, also in what it starts', () async {
    final realStdout = stdout;
    final later = Completer<Stdout>();
    await runMcpServer((transport) async {
      expect(stdout, same(stderr));
      expect(stdout, isNot(same(realStdout)));
      Timer.run(() => later.complete(stdout));
    });
    expect(await later.future, same(stderr));
    expect(stdout, same(realStdout));
  });

  test('the servers use it, and make no transport of their own', () {
    for (final server in const ['machine', 'cluster', 'dev']) {
      final source = File('bin/nix_infra_${server}_mcp.dart').readAsStringSync();
      expect(
          source,
          contains('void main(List<String> arguments) =>\n'
              '    runMcpServer((transport) => _start(arguments, transport));'));
      expect(source, isNot(contains('StdioServerTransport(')));
    }
  });

  test('a server that cannot reach a machine', () async {
    final dir = Directory.systemTemp.createTempSync('nix_infra_mcp_stdout_');
    addTearDown(() => dir.deleteSync(recursive: true));
    // An address of TEST-NET-1 (RFC 5737), with a recorded host key and a key
    // to log in with, so that the server tries to connect.
    File('${dir.path}/servers.yaml').writeAsStringSync(
        'servers:\n  web-1:\n    ip: 192.0.2.1\n    ssh_key: ./ssh/web-1\n');
    File('${dir.path}/known_hosts').writeAsStringSync('192.0.2.1 ssh-ed25519 '
        'AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f'
        '\n');
    Directory('${dir.path}/ssh').createSync();
    final made = await Process.run(findSshTool('ssh-keygen')!,
        ['-q', '-t', 'ed25519', '-N', '', '-f', '${dir.path}/ssh/web-1']);
    expect(made.exitCode, 0, reason: '${made.stderr}');
    File('${dir.path}/upload.txt').writeAsStringSync('hello');

    final process = await Process.start(
        Platform.resolvedExecutable,
        [
          'run', '--verbosity=error', 'bin/nix_infra_machine_mcp.dart', //
          '--project-dir=${dir.path}', '--ssh-timeout=2',
        ],
        environment: {
          for (final name in const ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'])
            if (Platform.environment[name] != null)
              name: Platform.environment[name]!,
          'SSH_KEY': 'test-key',
        },
        includeParentEnvironment: false);
    final stderrText = StringBuffer();
    final stderrDone =
        process.stderr.transform(utf8.decoder).forEach(stderrText.write);
    final lines = <String>[];
    final answers = StreamController<Map<String, dynamic>>.broadcast();
    final stdoutDone = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) {
      lines.add(line);
      try {
        answers.add(jsonDecode(line) as Map<String, dynamic>);
      } catch (_) {} // Reported below.
    });

    Future<Map<String, dynamic>> request(
        int id, String method, Map<String, dynamic> params) {
      final answer = answers.stream.firstWhere((m) => m['id'] == id);
      process.stdin.writeln(jsonEncode(
          {'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params}));
      return answer.timeout(const Duration(seconds: 90),
          onTimeout: () => fail('No answer to $method: $lines $stderrText'));
    }

    try {
      await request(1, 'initialize', {
        'protocolVersion': '2024-11-05',
        'capabilities': <String, dynamic>{},
        'clientInfo': {'name': 'nix-infra-test', 'version': '0.0.0'},
      });
      process.stdin
          .writeln('{"jsonrpc":"2.0","method":"notifications/initialized"}');
      process.stdin.writeln('not a message');

      final upload = await request(2, 'tools/call', {
        'name': 'file-upload',
        'arguments': {'target': 'web-1', 'local_path': 'upload.txt'},
      });
      expect('$upload', contains('web-1: ERROR - '));
      await request(3, 'tools/call', {
        'name': 'remote-command',
        'arguments': {'target': 'web-1', 'command': 'uptime'},
      });

      await process.stdin.close();
      for (var i = 0; i < 100 && !'$stderrText'.contains('Stdin closed'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    } finally {
      process.kill();
      await process.exitCode;
      await Future.wait([stdoutDone, stderrDone]);
    }

    for (final line in lines) {
      expect(jsonDecode(line), containsPair('jsonrpc', '2.0'), reason: line);
    }
    expect(lines, hasLength(3));

    // What would have been on stdout: the progress of the connection, and the
    // texts of mcp_dart.
    expect('$stderrText', matches(RegExp(r'^:', multiLine: true)));
    expect('$stderrText', contains('Error processing read buffer'));
    expect('$stderrText', contains('Stdin closed.'));
    // And the call log.
    expect([
      for (final line in LineSplitter.split('$stderrText'))
        if (line.contains('{"time"'))
          (jsonDecode(line.substring(line.indexOf('{'))) as Map)['tool'],
    ], ['file-upload', 'remote-command']);
  },
      skip: findSshTool('ssh-keygen') == null ? 'no ssh-keygen' : false,
      timeout: const Timeout(Duration(minutes: 3)));
}
