// The path rule of the MCP file tools
// (bin/mcp_server/utils/project_path.dart): the refused files, and the
// allowed folders of `configuration-files`. The order of the checks and the
// links out of the project folder are tested in file_upload_test.dart.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../bin/mcp_server/utils/project_path.dart';

void main() {
  late Directory base;
  late Directory project;
  late String projectReal;

  String inProject(String relative) => p.join(project.path, relative);

  void write(String relative, [String content = 'x']) =>
      File(inProject(relative))
        ..createSync(recursive: true)
        ..writeAsStringSync(content);

  void link(String relative, String target) =>
      Link(inProject(relative)).createSync(target, recursive: true);

  setUp(() {
    base = Directory.systemTemp.createTempSync('nix_infra_project_path_');
    project = Directory(p.join(base.path, 'proj'))..createSync();
    projectReal = project.resolveSymbolicLinksSync();
  });

  tearDown(() => base.deleteSync(recursive: true));

  Matcher refusedWith(String message) => throwsA(isA<ProjectPathException>()
      .having((e) => e.message, 'message', message));

  const protected = 'No files from ssh/, secrets/ or ca/ allowed';
  const refusedName = 'No server list, env file or key file allowed';

  group('refused folders', () {
    for (final folder in ['ssh', 'secrets', 'ca']) {
      test('$folder/, in any letter case and through a link', () {
        write('$folder/x.txt');
        link('to-folder', folder);
        link('to-file', '$folder/x.txt');
        for (final input in [
          folder,
          '$folder/',
          '$folder/x.txt',
          '${folder.toUpperCase()}/x.txt',
          'to-folder',
          'to-folder/x.txt',
          'to-file',
        ]) {
          expect(() => resolveProjectPath(project, input),
              refusedWith('$protected: $input'));
        }
      });
    }

    test('only at the top of the project', () {
      write('modules/ca/default.nix');
      expect(resolveProjectPath(project, 'modules/ca/default.nix'),
          p.join(projectReal, 'modules/ca/default.nix'));
    });

    // The file system of macOS also takes U+017F for an "s". There the real
    // path has the name on disk; elsewhere the file does not exist.
    test('a letter that the file system takes for another', () {
      write('ssh/x.txt');
      expect(() => resolveProjectPath(project, '\u017Fsh/x.txt'),
          throwsA(isA<ProjectPathException>()));
    });
  });

  group('refused file names', () {
    for (final name in [
      'servers.yaml',
      'servers.yml',
      'env',
      'prod.env',
      'node.key',
      'node.pem',
      'node.p12',
      'node.pfx',
      'id_rsa',
      'id_rsa.pub',
      'id_ed25519',
      'id_ecdsa_old',
    ]) {
      test('$name, in any letter case, folder and through a link', () {
        final upper = name.toUpperCase();
        write(name);
        write('other/$upper');
        link('links/notes.txt', '../$name');
        write('plain.txt');
        link('links/$name', '../plain.txt');
        for (final input in [
          name,
          'other/$upper',
          'links/notes.txt',
          'links/$name',
        ]) {
          expect(() => resolveProjectPath(project, input),
              refusedWith('$refusedName: $input'));
        }
      });
    }

    for (final name in [
      'servers.yaml.md',
      'my-servers.yaml',
      'environment.nix',
      'env.nix',
      'keyboard.nix',
      'node.crt',
      'my_id_rsa.nix',
    ]) {
      test('$name is allowed', () {
        write(name);
        expect(resolveProjectPath(project, name), p.join(projectReal, name));
      });
    }

    test('a folder may have such a name; its files are checked', () {
      write('env/default.nix');
      write('env/node.key');
      expect(resolveProjectPath(project, 'env'), p.join(projectReal, 'env'));
      expect(() => resolveProjectPath(project, 'env/node.key'),
          refusedWith('$refusedName: env/node.key'));
    });
  });

  test('refusedFiles: the file itself, a link, a hard link, another case', () {
    write('config/settings');
    write('config/other');
    link('config/alias', 'settings');
    link('config/named', 'settings');
    final hardLink = Process.runSync(
        'ln', [inProject('config/settings'), inProject('config/hard')]);
    expect(hardLink.exitCode, 0, reason: '${hardLink.stderr}');

    // The operator may have named a link too.
    for (final refused in ['config/settings', 'config/named']) {
      final refusedFiles = [inProject('missing'), inProject(refused)];
      for (final input in [
        'config/settings',
        'config/alias',
        'config/hard',
        if (File(inProject('config/SETTINGS')).existsSync()) 'config/SETTINGS',
      ]) {
        expect(
            () => resolveProjectPath(project, input,
                refusedFiles: refusedFiles),
            refusedWith('$refusedName: $input'));
      }
      expect(
          resolveProjectPath(project, 'config/other',
              refusedFiles: refusedFiles),
          p.join(projectReal, 'config/other'));
    }
  });

  test('control characters are refused', () {
    for (final input in ['a\nb', 'a\x00b', 'a\x7Fb', 'a\tb']) {
      expect(() => resolveProjectPath(project, input),
          refusedWith('No control characters allowed in a local path'));
    }
  });

  group('checkNoPrivateKey', () {
    void check(String content) {
      write('f.txt', content);
      checkNoPrivateKey(inProject('f.txt'), 'shown.txt');
    }

    final refused =
        refusedWith('No file with a private key in it allowed: shown.txt');

    for (final kind in [
      'PRIVATE KEY',
      'RSA PRIVATE KEY',
      'EC PRIVATE KEY',
      'ENCRYPTED PRIVATE KEY',
      'OPENSSH PRIVATE KEY',
      'PGP PRIVATE KEY BLOCK',
    ]) {
      test('refuses "$kind"', () {
        expect(() => check('-----BEGIN $kind-----\nAAAA\n'), refused);
      });
    }

    test('refuses a key inside JSON', () {
      expect(() => check(r'{"key": "-----BEGIN PRIVATE KEY-----\nAAAA\n"}'),
          refused);
    });

    test('refuses a key after 4 KiB, also across two reads', () {
      const header = '-----BEGIN PRIVATE KEY-----';
      const read = 64 * 1024;
      for (final before in [
        5000,
        read - header.length,
        read - header.length + 1,
        read - 10,
        read - 1,
        read,
        2 * read - 10,
      ]) {
        expect(() => check('${'x' * before}$header\n'), refused,
            reason: '$before characters before the key');
      }
    });

    test('allows certificates, public keys and other text', () {
      check('');
      check('-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n');
      check('-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n');
      check('Where to put the PRIVATE KEY of a node');
    });

    test('a file that cannot be read: the error names no real path', () {
      expect(() => checkNoPrivateKey(inProject('missing'), 'shown.txt'),
          refusedWith('Cannot read file: shown.txt'));
    });
  });

  group('AllowedProjectPaths', () {
    AllowedProjectPaths allowed(List<String> entries) =>
        AllowedProjectPaths(project, [for (final e in entries) inProject(e)]);

    test('an allowed folder and file, and what is below the folder', () {
      write('modules/a/default.nix');
      write('flake.nix');
      final paths = allowed(['modules', 'flake.nix']);
      for (final input in [
        'modules',
        'modules/',
        'modules/a',
        'modules/a/default.nix',
        'flake.nix',
      ]) {
        expect(paths.resolve(input), p.normalize(p.join(projectReal, input)));
      }
    });

    test('compares by segments: modules-private/ is not modules/', () {
      write('modules/a.nix');
      write('modules-private/a.nix');
      write('client/a.nix');
      write('flake.nix.bak');
      final paths = allowed(['modules', 'cli', 'flake.nix']);
      for (final input in [
        'modules-private',
        'modules-private/a.nix',
        'client/a.nix',
        'flake.nix.bak',
        '.',
      ]) {
        expect(() => paths.resolve(input),
            refusedWith('Not allowed for: $input'));
      }
    });

    test('the answer does not tell what exists elsewhere', () {
      write('ca/node.txt');
      final paths = allowed(['modules']);
      for (final input in ['ca/node.txt', 'ca/missing.txt', 'x/missing']) {
        expect(() => paths.resolve(input),
            refusedWith('Not allowed for: $input'));
      }
    });

    test('links out of the allowed folders are refused', () {
      write('modules/a.nix');
      write('modules-private/a.nix');
      write('ca/node.txt');
      Directory(p.join(base.path, 'outside')).createSync();
      link('modules/private', '../modules-private');
      link('modules/ca', '../ca');
      link('modules/out', '../../outside');
      link('modules/broken', 'missing');
      final paths = allowed(['modules']);
      for (final (input, message) in [
        ('modules/private', 'Not allowed for'),
        ('modules/private/a.nix', 'Not allowed for'),
        ('modules/ca', protected),
        ('modules/ca/node.txt', protected),
        ('modules/out', 'Path is outside the project folder'),
        ('modules/out/new.txt', 'Path is outside the project folder'),
        ('modules/broken', 'Local path not found'),
      ]) {
        expect(() => paths.resolve(input), refusedWith('$message: $input'));
      }
    });

    test('links between the allowed folders are followed', () {
      write('app_modules/a.nix');
      link('modules/app', '../app_modules');
      expect(allowed(['modules', 'app_modules']).resolve('modules/app/a.nix'),
          p.join(projectReal, 'app_modules/a.nix'));
    });

    test('an allowed folder that is a link inside the project', () {
      write('src/modules/a.nix');
      link('modules', 'src/modules');
      expect(allowed(['missing', 'modules']).resolve('modules/a.nix'),
          p.join(projectReal, 'src/modules/a.nix'));
    });

    test('a path that does not exist, for the caller to look or make', () {
      write('modules/a.nix');
      expect(allowed(['modules']).resolve('modules/new/deeper/b.nix'),
          p.join(projectReal, 'modules/new/deeper/b.nix'));
      expect(allowed(['app_modules']).resolve('app_modules/new.nix'),
          p.join(projectReal, 'app_modules/new.nix'));
      expect(() => allowed(['modules']).resolve('modules/new/node.key'),
          refusedWith('$refusedName: modules/new/node.key'));
    });
  });
}
