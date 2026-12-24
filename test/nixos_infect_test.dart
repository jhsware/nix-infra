// The scripts that install NixOS run only when they are the pinned ones, or
// the ones that the user named with a commit and a SHA-256.
//
// The shell text runs in a local shell. `curl` reads local files or is
// replaced by a script; nothing is downloaded. `dart run
// scripts/infect_pin.dart` compares the pin with the real files.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:nix_infra/nixos_infect.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

String _sha256(String text) =>
    crypto.sha256.convert(utf8.encode(text)).toString();

final _commit = 'c0' * 20;
final _hash = 'ab' * 32;

void main() {
  group('the source', () {
    Matcher refuses(String text) => throwsA(isA<FormatException>()
        .having((e) => e.message, 'message', contains(text)));

    test('without options it is the pin', () {
      final source = InfectSource.fromOptions();
      expect(source.isPinned, isTrue);
      expect(source.toString(), contains('pinned by this release'));
      expect(
          source.url,
          'https://raw.githubusercontent.com/jhsware/nixos-infect/'
          '$pinnedInfectCommit/nixos-infect');
      // The pin has the form that the options must have.
      InfectSource(commit: pinnedInfectCommit, sha256: pinnedInfectSha256);
      InfectSource(commit: _commit, sha256: pinnedNixInstallerSha256);
    });

    test('another commit', () {
      final source = InfectSource.fromOptions(commit: _commit, sha256: _hash);
      expect(source.isPinned, isFalse);
      expect(source.toString(), contains('$_commit (NOT the pinned version'));
      expect(source.url, endsWith('/$_commit/nixos-infect'));
      // The pinned commit with another hash is not the pin.
      expect(
          InfectSource(commit: pinnedInfectCommit, sha256: _hash).isPinned,
          isFalse);
    });

    test('a mutation', () {
      String url(String mutation) => InfectSource.fromOptions(
              commit: _commit, sha256: _hash, mutation: mutation)
          .url;
      expect(url('vmware'), endsWith('/$_commit/mutations/vmware'));
      expect(url('a b?c#d[1]'),
          endsWith('/$_commit/mutations/a%20b%3Fc%23d%5B1%5D'));
    });

    test('an option that belongs to another is missing', () {
      expect(() => InfectSource.fromOptions(commit: _commit),
          refuses('--infect-commit needs --infect-sha256'));
      expect(() => InfectSource.fromOptions(sha256: _hash),
          refuses('--infect-sha256 needs --infect-commit'));
      expect(
          () => InfectSource.fromOptions(mutation: 'vmware'),
          refuses('--mutation needs --infect-commit and --infect-sha256: '
              'mutations are not part of the version that nix-infra pins'));
      expect(() => InfectSource.fromOptions(mutation: 'vmware'),
          refuses("/<commit>/mutations/vmware' | shasum -a 256"));
    });

    for (final commit in [
      '', 'master', 'refs/heads/master', _commit.substring(1), //
      '${_commit}0', _commit.toUpperCase(), '$_commit\n',
    ]) {
      test('the commit ${jsonEncode(commit)} is refused', () {
        expect(() => InfectSource.fromOptions(commit: commit, sha256: _hash),
            refuses('expected the full commit hash, 40 characters'));
      });
    }

    for (final hash in ['', 'sha256-abc', _hash.substring(1), '$_hash\n']) {
      test('the SHA-256 ${jsonEncode(hash)} is refused', () {
        expect(() => InfectSource.fromOptions(commit: _commit, sha256: hash),
            refuses('expected 64 characters'));
      });
    }

    for (final mutation in ['', '..', '../nixos-infect', 'a/b', 'a\nb']) {
      test('the mutation ${jsonEncode(mutation)} is refused', () {
        expect(
            () => InfectSource.fromOptions(
                commit: _commit, sha256: _hash, mutation: mutation),
            refuses('--mutation'));
      });
    }
  });

  group('on the node', () {
    late Directory dir;
    late String bin;
    String local(String name) => path.join(dir.path, name);

    void writeScript(String file, String script) {
      File(file)
        ..createSync(recursive: true)
        ..writeAsStringSync('#!/bin/sh\n$script\n');
      expect(Process.runSync('chmod', ['755', file]).exitCode, 0);
    }

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nix_infra_infect_');
      bin = local('bin');
      Directory(local('tmp')).createSync();
      // The nodes have the one of coreutils.
      if (Platform.isMacOS) {
        writeScript(path.join(bin, 'sha256sum'), 'exec shasum -a 256 "\$@"');
      }
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Map<String, String> environment() =>
        {'PATH': '$bin:/usr/bin:/bin', 'TMPDIR': local('tmp')};

    group('fetch_checked', () {
      /// Runs the function for the file `source` and returns its exit code
      /// and what it printed.
      (int, String) fetch(String expected, {String protocols = '=file'}) {
        final result = Process.runSync(
            '/bin/sh',
            [
              '-c',
              '${fetchCheckedFunction(protocols: protocols)}\n'
                  'fetch_checked "\$@"',
              'sh', 'nixos-infect', 'file://${local('source')}', expected, //
              local('copy'),
            ],
            environment: environment(),
            includeParentEnvironment: false);
        expect(result.stderr, isEmpty);
        return (result.exitCode, result.stdout as String);
      }

      test('the right hash', () {
        File(local('source')).writeAsStringSync('echo hello\n');
        expect(fetch(_sha256('echo hello\n')), (0, ''));
        expect(File(local('copy')).readAsStringSync(), 'echo hello\n');
      });

      test('a wrong hash', () {
        File(local('source')).writeAsStringSync('echo other\n');
        final (exitCode, output) = fetch(_hash);
        expect(exitCode, 1);
        expect(
            output,
            'wrong SHA-256 of nixos-infect (file://${local('source')}): '
            'expected $_hash, got ${_sha256('echo other\n')}\n');
        expect(hasWrongHash('x\nNIX_INFRA_FAIL web-1: $output'), isTrue);
      });

      test('a missing file', () {
        final (exitCode, output) = fetch(_hash);
        expect(exitCode, 1);
        expect(output, startsWith('could not download nixos-infect from file'));
        expect(output, contains('curl: ('));
        expect(output, isNot(contains('\n')));
        expect(hasWrongHash('NIX_INFRA_FAIL web-1: $output'), isFalse);
      });

      test('an empty file', () {
        File(local('source')).writeAsStringSync('');
        final (exitCode, output) = fetch(_hash);
        expect(exitCode, 1);
        expect(output, contains('expected $_hash, got ${_sha256('')}'));
      });

      test('another protocol than https is refused', () {
        File(local('source')).writeAsStringSync('echo hello\n');
        final (exitCode, output) =
            fetch(_sha256('echo hello\n'), protocols: '=https');
        expect(exitCode, 1);
        expect(output, startsWith('could not download nixos-infect'));
        expect(fetchCheckedFunction(), contains("--proto '=https' "));
      });
    });

    group('the install script', () {
      // Prints its arguments and environment, runs what the Nix installer
      // URL names as the real one does, and reads its standard input.
      const infect = 'echo "infect run with <\$*>"\n'
          'echo "reboot=\${NO_REBOOT-} url=\${NIXOS_INFECT_URL-}"\n'
          'cat "\${NIX_INSTALL_URL#file://}" | sh\n'
          'cat >/dev/null\n';
      const installer = 'echo installer run\n';

      /// Runs the script as `installNixos` does, with [infect] and
      /// [installer] as the answers of the servers (null: not found).
      List<String> install(InfectSource source,
          {String? infectAnswer = infect,
          String? installerAnswer = installer}) {
        for (final (name, answer) in [
          ('infect-answer', infectAnswer),
          ('installer-answer', installerAnswer),
        ]) {
          if (answer != null) File(local(name)).writeAsStringSync(answer);
        }
        writeScript(
            path.join(bin, 'curl'),
            'while [ "\$1" != -o ]; do shift; done\n'
            'echo "\$3" >>${local('urls')}\n'
            'case "\$3" in\n'
            '  https://releases.nixos.org/*) from=installer-answer ;;\n'
            '  *) from=infect-answer ;;\n'
            'esac\n'
            '[ -f ${dir.path}/\$from ] || { echo "curl: (22) 404" >&2; exit 22; }\n'
            'cat ${dir.path}/\$from >"\$2"');
        writeScript(path.join(bin, 'lsblk'), 'echo sda');
        writeScript(path.join(bin, 'sleep'), '');
        writeScript(path.join(bin, 'reboot'), 'echo reboot');
        writeScript(local('system/bin/switch-to-configuration'), '');
        for (final file in ['etc/x', 'root/configuration.nix']) {
          File(local(file)).createSync(recursive: true);
        }
        final script = buildInstallScript(
                ClusterNode('web-1', '192.0.2.2', 2, 'test-key'),
                nixVersion: '26.05',
                infect: source)
            .replaceAll(pinnedInfectSha256, _sha256(infect))
            .replaceAll(pinnedNixInstallerSha256, _sha256(installer))
            .replaceAll('/sys/firmware/efi', local('efi'))
            .replaceAll('/nix/var/nix/profiles/system', local('system'))
            .replaceAll('/etc/nixos', local('etc'))
            .replaceAll('/root/', '${local('root')}/')
            .replaceAll('/boot/grub', local('grub'));
        File(local('install.sh')).writeAsStringSync(script);
        final result = Process.runSync(
            '/bin/bash', ['-c', 'bash -s <${local('install.sh')}'],
            environment: environment(), includeParentEnvironment: false);
        // The folder with the downloads is removed in every case.
        expect(Directory(local('tmp')).listSync(), isEmpty);
        return (result.stdout as String).trimRight().split('\n').sublist(2);
      }

      test('runs the pinned scripts', () {
        expect(install(InfectSource.pinned), [
          'mute=on',
          'infect run with <>',
          'reboot=true url=',
          'installer run',
          'NIX_INFRA_FACT web-1: no ${local('grub')}/grub.cfg, '
              'menu check skipped',
          'NIX_INFRA_OK web-1',
          'reboot',
        ]);
        expect(File(local('urls')).readAsLinesSync(), [
          'https://raw.githubusercontent.com/jhsware/nixos-infect/'
              '$pinnedInfectCommit/nixos-infect',
          'https://releases.nixos.org/nix/nix-$pinnedNixInstallerVersion/'
              'install',
        ]);
      });

      // The mutation downloads nixos-infect itself.
      test('runs a mutation with nixos-infect of the same commit', () {
        final output = install(InfectSource(
            commit: _commit, sha256: _sha256(infect), mutation: 'vmware'));
        expect(output.sublist(0, 4), [
          'mute=on',
          'infect run with <--apply>',
          'reboot= url=https://raw.githubusercontent.com/jhsware/'
              'nixos-infect/$_commit/nixos-infect',
          'installer run',
        ]);
        expect(File(local('urls')).readAsLinesSync().first,
            endsWith('/$_commit/mutations/vmware'));
      });

      void expectNothingChanged() =>
          expect(File(local('etc/configuration.nix')).existsSync(), isFalse);

      test('runs nothing when nixos-infect is another file', () {
        final output = install(InfectSource.pinned, infectAnswer: 'echo bad\n');
        expect(output.single,
            startsWith('NIX_INFRA_FAIL web-1: wrong SHA-256 of nixos-infect ('));
        expect(hasWrongHash('${output.single}\n'), isTrue);
        expectNothingChanged();
      });

      test('runs nothing when the Nix installer is another file', () {
        final output =
            install(InfectSource.pinned, installerAnswer: 'echo bad\n');
        expect(output.single,
            startsWith('NIX_INFRA_FAIL web-1: wrong SHA-256 of the Nix inst'));
        expect(hasWrongHash('${output.single}\n'), isTrue);
        expectNothingChanged();
      });

      test('runs nothing when a download fails', () {
        final output = install(InfectSource.pinned, installerAnswer: null);
        expect(
            output.single,
            startsWith('NIX_INFRA_FAIL web-1: could not download the Nix '
                'installer from https://releases.nixos.org/'));
        expect(output.single, contains('curl: (22) 404'));
        expect(hasWrongHash(output.single), isFalse);
        expectNothingChanged();
      });
    });
  });

  // Runs the real CLI entry point, so it compiles nix-infra once per test.
  group('the command line', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('nix_infra_infect_'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<(int, String)> provision(String group, List<String> options) async {
      const passThrough = ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'];
      final r = await Process.run(
        Platform.resolvedExecutable,
        [
          'run', '--verbosity=error', 'bin/nix_infra.dart', //
          group, 'provision', '-d', dir.path, '--ssh-key=test-key', '--batch',
          '--node-names=x', '--nixos-version=26.05', '--location=hel1',
          '--machine-type=cx22', ...options,
        ],
        environment: {
          for (final name in passThrough) name: ?Platform.environment[name],
        },
        includeParentEnvironment: false,
      );
      return (r.exitCode, '${r.stdout}${r.stderr}');
    }

    for (final (group, options, text) in [
      ('fleet', ['--mutation=vmware'], '--mutation needs --infect-commit'),
      ('cluster', ['--infect-commit=$_commit'], 'needs --infect-sha256'),
      (
        'fleet',
        ['--infect-commit=master', '--infect-sha256=$_hash'],
        'expected the full commit hash',
      ),
    ]) {
      test('$group provision $options is a usage error', () async {
        final (exitCode, output) = await provision(group, options);
        expect(exitCode, 64, reason: output);
        expect(output, contains(text));
        expect(output, contains('For development: install with a script'));
      });
    }

    test('valid options get past the check', () async {
      final (exitCode, output) = await provision('fleet', [
        '--mutation=vmware',
        '--infect-commit=$_commit',
        '--infect-sha256=$_hash',
      ]);
      expect(exitCode, 1, reason: output);
      expect(output, contains('No provider configuration found'));
    });
  }, timeout: const Timeout(Duration(minutes: 2)));
}
