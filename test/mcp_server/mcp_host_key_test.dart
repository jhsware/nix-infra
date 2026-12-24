// The MCP servers refuse a machine whose host key is not recorded, through
// their real entry points: every tool that connects gives an error that names
// the command to run, and known_hosts is not written. No machine is contacted.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nix_infra_mcp_host_key_');
    // An address of TEST-NET-1 (RFC 5737).
    File('${dir.path}/servers.yaml').writeAsStringSync(
        'servers:\n  web-1:\n    ip: 192.0.2.10\n    ssh_key: ./ssh/web-1\n');
    File('${dir.path}/upload.txt').writeAsStringSync('hello');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  const calls = {
    'remote-command': {'target': 'web-1', 'command': 'uptime'},
    'journalctl': {'target': 'web-1', 'options': '-n 5'},
    'systemctl': {'target': 'web-1', 'command': 'status'},
    'system-stats': {'target': 'web-1', 'operation': 'health'},
    'file-upload': {'target': 'web-1', 'local_path': 'upload.txt'},
  };

  for (final (server, tools) in [
    ('machine', calls),
    (
      'cluster',
      {
        ...calls,
        'etcd': {'target': 'web-1', 'query': 'member list'},
      }
    ),
  ]) {
    test('nix_infra_${server}_mcp.dart', () async {
      final process = await Process.start(
          Platform.resolvedExecutable,
          [
            'run', '--verbosity=error', 'bin/nix_infra_${server}_mcp.dart', //
            '--project-dir=${dir.path}',
          ],
          environment: {
            for (final name in const ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'])
              if (Platform.environment[name] != null)
                name: Platform.environment[name]!,
            'SSH_KEY': 'test-key',
          },
          includeParentEnvironment: false);
      final stderrText = StringBuffer();
      process.stderr.transform(utf8.decoder).listen(stderrText.write);
      final answers = StreamIterator(process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .where((line) => line.startsWith('{')));

      void send(Map<String, dynamic> message) =>
          process.stdin.writeln(jsonEncode({'jsonrpc': '2.0', ...message}));

      Future<Map<String, dynamic>> answer(int id) async {
        while (await answers
            .moveNext()
            .timeout(const Duration(seconds: 90))) {
          final message = jsonDecode(answers.current) as Map<String, dynamic>;
          if (message['id'] == id) return message;
        }
        fail('The server ended: $stderrText');
      }

      try {
        send({
          'id': 1,
          'method': 'initialize',
          'params': {
            'protocolVersion': '2024-11-05',
            'capabilities': <String, dynamic>{},
            'clientInfo': {'name': 'nix-infra-test', 'version': '0.0.0'},
          },
        });
        await answer(1);
        send({'method': 'notifications/initialized'});

        var id = 1;
        for (final MapEntry(key: name, value: arguments) in tools.entries) {
          send({
            'id': ++id,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments},
          });
          final result = (await answer(id))['result'] as Map<String, dynamic>;
          final text = '${(result['content'] as List).single['text']}';
          expect(result['isError'], isTrue, reason: '$name: $text');
          expect(
              text,
              contains('No host key is recorded for web-1. Run: nix-infra '
                  'ssh-key record-host --target=web-1'),
              reason: name);
          expect(text, isNot(contains(dir.path)), reason: name);
        }
        expect(dir.listSync().map((e) => e.uri.pathSegments.last),
            isNot(contains(contains('known_hosts'))));
      } finally {
        process.kill();
        await process.exitCode;
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
