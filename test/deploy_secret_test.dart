// deploySecretOnRemote of lib/secrets.dart, and with it runSsh of
// lib/ssh_identity.dart, with a program `ssh` that records its arguments and
// its input.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

const _value = 'p\'a"s\$s\nwörd';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nix_infra_deploy_secret_');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  /// Deploys the secret [name] with the `ssh` [script].
  Future<(int, String)> deploy(String name, String script) async {
    final ssh = File(path.join(dir.path, 'bin', 'ssh'))
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\n$script\n');
    expect(Process.runSync('chmod', ['755', ssh.path]).exitCode, 0);
    final process = await Process.start(
      Platform.resolvedExecutable,
      ['run', '--verbosity=error', 'test/support/deploy_secret.dart', name],
      environment: {
        for (final name in const ['HOME', 'PUB_CACHE', 'TMPDIR'])
          if (Platform.environment[name] != null)
            name: Platform.environment[name]!,
        'PATH': '${dir.path}/bin:${Platform.environment['PATH']}',
        'LOG': dir.path,
      },
      includeParentEnvironment: false,
    );
    process.stdin.add(utf8.encode(_value));
    await process.stdin.close();
    final output = StringBuffer();
    await Future.wait([
      process.stdout.transform(utf8.decoder).forEach(output.write),
      process.stderr.transform(utf8.decoder).forEach(output.write),
    ]);
    return (await process.exitCode, '$output');
  }

  const timeout = Timeout(Duration(minutes: 2));

  test('the value goes to stdin only, the name is quoted', () async {
    final (exitCode, output) = await deploy(r"my $(id) 'secret'",
        r'printf "<%s>" "$@" > "$LOG/args"; cat > "$LOG/input"');
    expect(exitCode, 0, reason: output);
    expect(
        File(path.join(dir.path, 'args')).readAsStringSync(),
        '<-o><IdentityAgent=none><-o><IdentitiesOnly=yes>'
        '<-o><IdentityFile=none><-o><ForwardAgent=no>'
        '<-i></project/ssh/test-key>'
        '<-o><UserKnownHostsFile=/project/known_hosts>'
        '<-o><GlobalKnownHostsFile=/dev/null><-o><HashKnownHosts=no>'
        '<-o><UpdateHostKeys=no><-o><StrictHostKeyChecking=accept-new>'
        '<root@192.0.2.1>'
        r"<systemd-creds encrypt - '/root/secrets/my $(id) '\''secret'\'''>");
    expect(File(path.join(dir.path, 'input')).readAsStringSync(), _value);
    expect(output, isEmpty);
  }, timeout: timeout);

  test('a failure names the secret, the node and the reason, not the value',
      () async {
    // Ends before it has read the value.
    final (exitCode, output) =
        await deploy('db.password', 'echo "no TPM" >&2; exit 4');
    expect(exitCode, 1);
    expect(
        output,
        'Exception: Encrypting the secret "db.password" failed on web-1 '
        '(exit 4):\nno TPM');
  }, timeout: timeout);

  test('an invalid name is refused, and ssh does not run', () async {
    final (exitCode, output) = await deploy('../x', r'touch "$LOG/args"');
    expect(exitCode, 1);
    expect(output, startsWith('Invalid secret name "../x"'));
    expect(File(path.join(dir.path, 'args')).existsSync(), isFalse);
  }, timeout: timeout);
}
