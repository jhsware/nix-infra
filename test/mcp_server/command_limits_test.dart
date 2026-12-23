// The start arguments --command-timeout and --max-output of the MCP servers.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../bin/mcp_server/command_limits.dart';

void main() {
  (int, int) limits(List<String> arguments) {
    final limits = commandLimitsOf(arguments);
    return (limits.timeout.inSeconds, limits.maxOutputBytes);
  }

  test('the defaults: 60 seconds and 1 MiB', () {
    expect(limits([]), (60, 1048576));
    expect(limits(['--ssh-timeout=5', '--project-dir=.']), (60, 1048576));
  });

  test('each argument changes its own limit', () {
    expect(limits(['--command-timeout=5']), (5, 1048576));
    expect(limits(['--max-output=1000']), (60, 1000));
    expect(limits(['--max-output=1000', '--command-timeout=5']), (5, 1000));
  });

  for (final value in ['0', '-1', '', 'x', '1.5', '1 ', '1s', '9999999999']) {
    test('the value "$value" is refused', () {
      for (final flag in ['--command-timeout=', '--max-output=']) {
        expect(
            () => limits(['$flag$value']),
            throwsA(isA<FormatException>()
                .having((e) => e.message, 'message', contains(flag))));
      }
    });
  }

  for (final server in ['machine', 'cluster']) {
    test('nix-infra-$server-mcp does not start with a wrong value', () async {
      final result = await Process.run(Platform.resolvedExecutable, [
        'run',
        '--verbosity=error',
        'bin/nix_infra_${server}_mcp.dart',
        '--command-timeout=0',
      ]);
      expect(result.exitCode, 2, reason: '${result.stdout}${result.stderr}');
      expect(
          '${result.stderr}'.trim(),
          'ERROR! --command-timeout="0": the value must be a whole number '
          'from 1 to 999999999');
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
