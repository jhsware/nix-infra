// lib/docker_registry.dart: the check of the manifest in an image archive,
// the text of the commands for the registry node, and `registry
// publish-image` with a program `ssh` that records its arguments.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/docker_registry.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

const _id = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

String _manifest(Object? config) => jsonEncode([
      {
        'Config': config,
        'RepoTags': ['app:1'],
        'Layers': <String>[],
      }
    ]);

Matcher _throwsText(Object text) =>
    throwsA(isA<Exception>().having((e) => '$e', 'text', text));

/// The arguments that `podman push`, `podman rmi` and `docker search` get
/// when a real shell runs [command]; `podman images` prints `IMAGE`.
List<String> _run(String command) {
  final result = Process.runSync('/bin/sh', [
    '-c',
    r'''
podman() {
  if [ "$1" = images ]; then
    shift
    printf 'images' >&2; printf ' <%s>' "$@" >&2; echo >&2
    echo IMAGE
  else
    printf '<%s>' "$@"; echo
  fi
}
docker() { printf '<%s>' "$@"; echo; }
'''
        '$command',
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  for (final line in LineSplitter.split(result.stderr as String)) {
    expect(line, 'images <--format> <{{.ID}}> <0123456789ab>');
  }
  return LineSplitter.split(result.stdout as String).toList();
}

void main() {
  group('imageIdOfManifest', () {
    String idOf(String manifest) =>
        imageIdOfManifest(manifest, file: 'app.tar');

    test('gives the first 12 characters of the id', () {
      expect(idOf(_manifest('blobs/sha256/$_id')), '0123456789ab');
      expect(idOf(_manifest('blobs/sha256/0123456789ab')), '0123456789ab');
    });

    test('refuses an id that is not 12 to 64 hexadecimal characters', () {
      for (final id in [
        '',
        r'$(id)',
        r'0123456789ab$(id)',
        '`id`',
        '../../x',
        '0123456789a',
        '${_id}0',
        '0123456789AB',
        '0123456789ab\n',
        '0123456789ab;id',
        '--help-me-now',
      ]) {
        expect(() => idOf(_manifest('blobs/sha256/$id')),
            _throwsText(contains('The image archive "app.tar" cannot be used')),
            reason: id);
      }
    });

    test('refuses another shape', () {
      for (final manifest in [
        '',
        'not json',
        'null',
        '{}',
        '[]',
        '[1]',
        '[{}]',
        _manifest(null),
        _manifest(1),
        _manifest('$_id.json'),
        _manifest('blobs/$_id'),
        _manifest('x/y/$_id'),
        _manifest('blobs/sha256/$_id/more'),
      ]) {
        expect(() => idOf(manifest),
            _throwsText(contains('The image archive "app.tar" cannot be used')),
            reason: manifest);
      }
    });
  });

  group('the commands for the registry node', () {
    test('push', () {
      expect(
          pushImageCommand('0123456789ab',
              registryIp: '10.10.93.0', name: 'app', tag: '1.0'),
          r"podman push $(podman images --format '{{.ID}}' '0123456789ab') "
          "'10.10.93.0:5000/apps/app:latest' && "
          r"podman push $(podman images --format '{{.ID}}' '0123456789ab') "
          "'10.10.93.0:5000/apps/app:1.0'");
    });

    test('a name and a tag are part of one word', () {
      for (final value in ['a b', "it's", r'$(id)', '`id`', 'a;id', 'a && b']) {
        final command = pushImageCommand('0123456789ab',
            registryIp: '10.10.93.0', name: value, tag: value);
        expect(_run(command), [
          '<push><IMAGE><10.10.93.0:5000/apps/$value:latest>',
          '<push><IMAGE><10.10.93.0:5000/apps/$value:$value>',
        ]);
      }
      expect(
          () => pushImageCommand('0123456789ab',
              registryIp: '10.10.93.0', name: 'a\nid', tag: '1'),
          _throwsText(startsWith('Unsafe value for image name ')));
    });

    test('remove and search', () {
      expect(_run(removeImageCommand('0123456789ab')), ['<rmi><IMAGE>']);
      expect(_run(searchImagesCommand('10.10.93.0')),
          ['<search><10.10.93.0:5000/>']);
    });
  });

  test('registryOverlayIp', () {
    final node = ClusterNode('registry001', '192.0.2.1', 1, 'test-key');
    expect(registryOverlayIp({'registry001': '10.10.93.0'}, node),
        '10.10.93.0');
    expect(
        () => registryOverlayIp({'other': '10.10.93.0'}, node),
        _throwsText('Exception: The registry node registry001 has no overlay '
            'address'));
    expect(() => registryOverlayIp({'registry001': r'$(id)'}, node),
        _throwsText(endsWith('it is not an IP address')));
  });

  /// The CLI with `ssh` replaced by a script, in a project folder and with an
  /// archive whose paths have blanks, quotes and `$`.
  group('registry publish-image', () {
    late Directory temp;
    late Directory project;
    late Directory log;
    late File archive;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('nix_infra_publish_image_');
      project = Directory(path.join(temp.path, r"my project's $folder"))
        ..createSync();
      File(path.join(project.path, 'servers.yaml')).writeAsStringSync('''
servers:
  registry001:
    ip: 192.0.2.1
    ssh_key: ./ssh/key
''');
      log = Directory(path.join(temp.path, 'log'))..createSync();
      // Appends its arguments to `args`, and its input to `input`.
      final ssh = File(path.join(temp.path, 'bin', 'ssh'))
        ..createSync(recursive: true)
        ..writeAsStringSync(r'''
#!/bin/sh
{ printf '<%s>' "$@"; echo; } >> "$FAKE_SSH_LOG/args"
for command; do :; done
case "$command" in "$FAKE_SSH_FAIL"*) echo 'fake error' >&2; exit 3;; esac
cat >> "$FAKE_SSH_LOG/input"
''');
      expect(Process.runSync('chmod', ['755', ssh.path]).exitCode, 0);
      archive = File(path.join(temp.path, r"the image's $file.tar"));
    });

    tearDown(() => temp.deleteSync(recursive: true));

    void writeArchive(String manifest) {
      File(path.join(temp.path, 'manifest.json')).writeAsStringSync(manifest);
      // Larger than the buffer of a pipe.
      File(path.join(temp.path, 'layer'))
          .writeAsBytesSync(List.filled(300000, 7));
      final result = Process.runSync('tar',
          ['-cf', archive.path, '-C', temp.path, 'manifest.json', 'layer']);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    Future<ProcessResult> publish({String failingCommand = 'none'}) =>
        Process.run(
          Platform.resolvedExecutable,
          [
            'run', '--verbosity=error', 'bin/nix_infra.dart', //
            'registry', 'publish-image', '-d', project.path,
            '--target=registry001', '--ssh-key=test-key', '--batch',
            '--use-localhost', '--file=${archive.path}',
            '--image-name=my app', r'--image-tag=$(id)',
          ],
          environment: {
            for (final name in const ['HOME', 'PUB_CACHE', 'TMPDIR'])
              if (Platform.environment[name] != null)
                name: Platform.environment[name]!,
            'PATH': '${temp.path}/bin:${Platform.environment['PATH']}',
            'FAKE_SSH_LOG': log.path,
            'FAKE_SSH_FAIL': failingCommand,
          },
          includeParentEnvironment: false,
        );

    test('loads the archive over stdin, pushes both tags and removes it',
        () async {
      writeArchive(_manifest('blobs/sha256/$_id'));
      final result = await publish();
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');

      final options = '<-o><IdentityAgent=none><-o><IdentitiesOnly=yes>'
          '<-o><IdentityFile=none><-o><ForwardAgent=no>'
          '<-i><${project.path}/ssh/key>'
          '<-o><UserKnownHostsFile="${project.path}/known_hosts">'
          '<-o><GlobalKnownHostsFile=/dev/null><-o><HashKnownHosts=no>'
          '<-o><UpdateHostKeys=no><-o><StrictHostKeyChecking=accept-new>'
          '<root@192.0.2.1>';
      expect(File(path.join(log.path, 'args')).readAsLinesSync(), [
        '$options<podman load>',
        '$options<${pushImageCommand('0123456789ab', registryIp: '127.0.0.1', name: 'my app', tag: r'$(id)')}>',
        '$options<${removeImageCommand('0123456789ab')}>',
      ]);
      expect(File(path.join(log.path, 'input')).readAsBytesSync(),
          archive.readAsBytesSync());
    }, timeout: const Timeout(Duration(minutes: 2)));

    for (final (command, step, count) in [
      // ssh ends before it has read the archive.
      ('podman load', 'Loading the image', 1),
      ('podman push', 'Pushing the image to the registry', 2),
    ]) {
      test('stops when `$command` fails, and names the step', () async {
        writeArchive(_manifest('blobs/sha256/$_id'));
        final result = await publish(failingCommand: command);
        expect(result.exitCode, 1);
        final output = '${result.stdout}${result.stderr}';
        expect(output, contains('$step failed on registry001 (exit 3)'));
        expect(output, contains('fake error'));
        expect(File(path.join(log.path, 'args')).readAsLinesSync(),
            hasLength(count));
      }, timeout: const Timeout(Duration(minutes: 2)));
    }

    test('an archive with a bad id: nothing is sent', () async {
      writeArchive(_manifest(r'blobs/sha256/$(id)'));
      final result = await publish();
      expect(result.exitCode, 1);
      expect('${result.stdout}${result.stderr}', contains('cannot be used'));
      expect(log.listSync(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a file that is not an archive: nothing is sent', () async {
      archive.writeAsStringSync('not an archive');
      final result = await publish();
      expect(result.exitCode, 1);
      expect('${result.stdout}${result.stderr}',
          contains('Cannot read manifest.json of the image archive'));
      expect(log.listSync(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
