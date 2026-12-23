import 'dart:io';

import 'package:test/test.dart';

/// `--env` through the real entry points of the CLI and the MCP servers: a
/// file that was given and does not exist stops the start, the default
/// `<project>/.env` may be missing. The path rules are tested in
/// load_env_test.dart.
///
/// Compiles the entry point once per test. No test contacts a machine: the
/// project folder has no servers.yaml, and there is no HCLOUD_TOKEN.
void main() {
  const timeout = Timeout(Duration(minutes: 2));
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nix_infra_env_file_');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  /// Runs `dart run bin/<script> <args>` with only what `dart run` needs from
  /// the process environment, so a SSH_KEY or HCLOUD_TOKEN of the developer's
  /// shell does not leak in.
  Future<ProcessResult> run(String script, List<String> args) {
    const passThrough = ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'];
    return Process.run(
      Platform.resolvedExecutable,
      ['run', '--verbosity=error', 'bin/$script', ...args],
      workingDirectory: Directory.current.path,
      environment: {
        for (final name in passThrough)
          if (Platform.environment[name] != null)
            name: Platform.environment[name]!,
      },
      includeParentEnvironment: false,
    );
  }

  group('nix-infra', () {
    test('a missing --env file stops a command with exit code 1', () async {
      // The default .env is not used instead of the given file.
      File('${dir.path}/.env').writeAsStringSync('SSH_KEY=test-key\n');
      final r = await run('nix_infra.dart', [
        'fleet', 'cmd', '-d', dir.path, '--env=missing.env', //
        '--target=x', 'uptime',
      ]);
      final output = '${r.stdout}${r.stderr}';
      expect(r.exitCode, 1, reason: output);
      expect(
          r.stdout,
          contains('ERROR: The --env file does not exist: '
              '${dir.path}/missing.env'));
      expect(output, isNot(contains('No provider configuration found')));
    }, timeout: timeout);

    test('an absolute --env path is read', () async {
      final file = File('${dir.path}/custom.env')
        ..writeAsStringSync('SSH_KEY=test-key\n');
      final r = await run('nix_infra.dart', [
        'fleet', 'cmd', '-d', dir.path, '--env=${file.path}', //
        '--target=x', 'uptime',
      ]);
      final output = '${r.stdout}${r.stderr}';
      expect(output, isNot(contains('No SSH key configured')));
      // The next step: finding a provider.
      expect(output, contains('No provider configuration found'));
    }, timeout: timeout);

    test('init stops on a missing --env file and creates nothing', () async {
      final r = await run('nix_infra.dart',
          ['init', '-d', dir.path, '--batch', '--env=missing.env']);
      expect(r.exitCode, 1, reason: '${r.stdout}${r.stderr}');
      expect(
          r.stdout,
          contains('ERROR: The --env file does not exist: '
              '${dir.path}/missing.env'));
      expect(dir.listSync(), isEmpty);
    }, timeout: timeout);
  });

  group('MCP servers', () {
    for (final script in [
      'nix_infra_machine_mcp.dart',
      'nix_infra_cluster_mcp.dart',
    ]) {
      test('$script: a missing --env file stops the start', () async {
        final r = await run(
            script, ['--project-dir=${dir.path}', '--env=missing.env']);
        expect(r.exitCode, 2, reason: '${r.stdout}${r.stderr}');
        expect(
            '${r.stderr}'.trim(),
            'ERROR! The --env file does not exist: '
            '${dir.path}/missing.env');
      }, timeout: timeout);
    }

    for (final script in [
      'nix_infra_machine_mcp.dart',
      'nix_infra_cluster_mcp.dart',
      'nix_infra_dev_mcp.dart',
    ]) {
      test('$script: the default .env may be missing', () async {
        final r = await run(script, ['--project-dir=${dir.path}']);
        // The step after the configuration is loaded.
        expect('${r.stderr}'.trim(), 'ERROR! env-var SSH_KEY is missing');
        expect(r.exitCode, 2);
      }, timeout: timeout);
    }
  });
}
