// Where `file-upload` may write on a node
// (bin/mcp_server/utils/remote_path.dart): the check of `remote_path` and
// the start argument --upload-root of the MCP servers. The checks on the
// node are tested with a local `sshd` in file_upload_test.dart.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../bin/mcp_server/utils/remote_path.dart';

void main() {
  const root = '/root/uploads';

  group('resolveRemotePath', () {
    for (final (input, path) in [
      (null, root),
      ('', root),
      ('/root/uploads', root),
      ('/root/uploads/', root),
      ('//root//uploads', root),
      ('/root/./uploads/.', root),
      ('/root/uploads/a', '/root/uploads/a'),
      ('/root/uploads/a//b/', '/root/uploads/a/b'),
      ('/root/uploads/..a', '/root/uploads/..a'),
    ]) {
      test('${jsonEncode(input)} gives $path', () {
        expect(resolveRemotePath(root, input), path);
      });
    }

    for (final (input, reason) in [
      ('/', '--upload-root'),
      ('/root', '--upload-root'),
      ('/etc/nixos/configuration.nix', '--upload-root'),
      ('/root/uploads-2', '--upload-root'),
      ('/root/uploads2/a', '--upload-root'),
      ('/ROOT/uploads', '--upload-root'),
      ('/root/uploads/..', '".."'),
      ('/root/uploads/../secrets', '".."'),
      // Back in the root, and still refused: a link could be on the way.
      ('/root/uploads/a/../b', '".."'),
      ('/etc/../root/uploads', '".."'),
      ('uploads', 'absolute'),
      ('./uploads', 'absolute'),
      ('~/uploads', 'absolute'),
      (' /root/uploads', 'absolute'),
      ('/root/uploads\n', 'control character'),
      ('/root/uploads/a\x00b', 'control character'),
      ('/root/uploads/\x1b[2J', 'control character'),
    ]) {
      test('refuses ${jsonEncode(input)}: $reason', () {
        expect(
            () => resolveRemotePath(root, input),
            throwsA(isA<RemotePathException>()
                .having((e) => e.message, 'message', contains(reason))
                .having((e) => e.message, 'one line', isNot(contains('\n')))));
      });
    }

    test('the error names the upload root in force', () {
      expect(
          () => resolveRemotePath('/srv/files', '/root/uploads'),
          throwsA(isA<RemotePathException>()
              .having((e) => e.message, 'message', contains('/srv/files'))));
    });
  });

  test('isBelowRoot compares what the node answers by segments', () {
    expect(isBelowRoot('/data/up', '/data/up/a'), isTrue);
    for (final real in [
      '/data/up',
      '/data/up2',
      '/data',
      '/',
      '/etc',
      '/data/up/../x',
      'data/up/a',
      '',
    ]) {
      expect(isBelowRoot('/data/up', real), isFalse, reason: real);
    }
  });

  group('--upload-root', () {
    test('the default, and the last value given', () {
      expect(uploadRootOf([]), root);
      expect(uploadRootOf(['--ssh-timeout=5', '--project-dir=.']), root);
      expect(uploadRootOf(['--upload-root=/srv/files/']), '/srv/files');
      expect(uploadRootOf(['--upload-root=/a', '--upload-root=/b/./c']),
          '/b/c');
    });

    for (final value in [
      '',
      '/',
      '//',
      '/.',
      'uploads',
      '~/uploads',
      '/srv/..',
      '/srv/../etc',
      '/srv/a\nb',
    ]) {
      test('the value ${jsonEncode(value)} is refused', () {
        expect(
            () => uploadRootOf(['--upload-root=$value']),
            throwsA(isA<FormatException>().having(
                (e) => e.message, 'message', startsWith('--upload-root='))));
      });
    }

    for (final server in ['machine', 'cluster']) {
      test('nix-infra-$server-mcp does not start with a wrong value', () async {
        final result = await Process.run(Platform.resolvedExecutable, [
          'run',
          '--verbosity=error',
          'bin/nix_infra_${server}_mcp.dart',
          '--upload-root=/',
        ]);
        expect(result.exitCode, 2, reason: '${result.stdout}${result.stderr}');
        expect(
            '${result.stderr}'.trim(),
            'ERROR! --upload-root="/": the whole file system cannot be the '
            'upload root');
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  });
}
