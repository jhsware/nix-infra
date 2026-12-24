// scripts/check_release_tree.sh, which build.sh runs before it builds a
// release (docs/SECURITY.md "Releases"). Uses a new git repository in a
// temporary folder; build.sh itself is only parsed, never run.

import 'dart:io';

import 'package:test/test.dart';

void main() {
  late Directory dir;

  // Without the git settings of the user, such as signed commits.
  final environment = {
    'GIT_CONFIG_GLOBAL': '/dev/null',
    'GIT_CONFIG_NOSYSTEM': '1',
    for (final role in ['AUTHOR', 'COMMITTER']) ...{
      'GIT_${role}_NAME': 'Test',
      'GIT_${role}_EMAIL': 'test@example.com',
    },
  };

  void git(List<String> arguments) {
    final r = Process.runSync(
      'git',
      arguments,
      workingDirectory: dir.path,
      environment: environment,
    );
    expect(r.exitCode, 0, reason: 'git $arguments: ${r.stderr}');
  }

  (int, String) check() {
    final script = File('scripts/check_release_tree.sh').absolute.path;
    final r = Process.runSync(
      'bash',
      [script],
      workingDirectory: dir.path,
      environment: environment,
    );
    return (r.exitCode, '${r.stdout}${r.stderr}');
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nix_infra_release_tree_');
    File(
      '${dir.path}/pubspec.yaml',
    ).writeAsStringSync('name: x\nversion: 1.2.3-beta\n');
    git(['init', '--quiet']);
    git(['add', '.']);
    git(['commit', '--quiet', '-m', 'first']);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('accepts a clean tree with the tag of the version', () {
    git(['tag', 'other']);
    git(['tag', 'v1.2.3-beta']);
    expect(check(), (0, ''));
  });

  test('refuses a changed file', () {
    git(['tag', 'v1.2.3-beta']);
    File(
      '${dir.path}/pubspec.yaml',
    ).writeAsStringSync('name: y\nversion: 1.2.3-beta\n');
    final (exitCode, output) = check();
    expect(exitCode, 1);
    expect(output, contains('not clean'));
    expect(output, contains(' M pubspec.yaml'));
  });

  test('refuses a new file', () {
    git(['tag', 'v1.2.3-beta']);
    File('${dir.path}/new.dart').writeAsStringSync('');
    final (exitCode, output) = check();
    expect(exitCode, 1);
    expect(output, contains('?? new.dart'));
  });

  for (final tag in [
    null,
    '1.2.3-beta',
    'v1.2.3',
    'v1.2.3-beta2',
    'v1x2.3-beta',
  ]) {
    test('refuses a commit with the tag $tag', () {
      if (tag != null) git(['tag', tag]);
      final (exitCode, output) = check();
      expect(exitCode, 1);
      expect(output, contains('no tag v1.2.3-beta'));
      expect(output, contains('Tags of this commit: ${tag ?? 'none'}'));
    });
  }

  test('refuses a commit after the tag', () {
    git(['tag', 'v1.2.3-beta']);
    git(['commit', '--quiet', '--allow-empty', '-m', 'second']);
    expect(check().$1, 1);
  });

  test('refuses a folder that is not a git repository', () {
    Directory('${dir.path}/.git').deleteSync(recursive: true);
    expect(check().$1, isNot(0));
  });

  test('build.sh has no syntax error', () {
    final r = Process.runSync('bash', ['-n', 'build.sh']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
  });
}
