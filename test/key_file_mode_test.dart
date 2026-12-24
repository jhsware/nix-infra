// The warning about a private key file or a key map that other users of the
// computer can access (lib/key_file_mode.dart), and where it is given.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/key_file_mode.dart';
import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/ssh_key_errors.dart';
import 'package:nix_infra/ssh_key_map.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late List<String> warnings;

  setUp(() {
    // A new folder for each test: a file is warned about once in a process.
    dir = Directory.systemTemp.createTempSync('nix_infra_key_mode_');
    warnings = [];
    final sink = keyFileWarningSink;
    keyFileWarningSink = warnings.add;
    addTearDown(() {
      keyFileWarningSink = sink;
      keyFileWarningNamesPath = true;
      dir.deleteSync(recursive: true);
    });
  });

  File fileWith(String name, String mode, {String content = 'x'}) {
    final file = File(path.join(dir.path, name))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    expect(Process.runSync('chmod', [mode, file.path]).exitCode, 0);
    return file;
  }

  group('warnIfOthersHaveAccess', () {
    for (final mode in ['640', '604', '620', '601']) {
      test('warns for mode $mode, once, with the chmod to run', () {
        final file = fileWith("it's a key", mode);
        warnIfOthersHaveAccess(file.path, 'key');
        warnIfOthersHaveAccess(file.path, 'key');
        expect(warnings, [
          'WARNING: Other users of this computer have access to the key. '
              "Run: chmod 600 '${dir.path}/it'\\''s a key'",
        ]);
      });
    }

    test('warns for each file', () {
      for (final name in ['a', 'b']) {
        warnIfOthersHaveAccess(fileWith(name, '644').path, 'key');
      }
      expect(warnings, hasLength(2));
    });

    test('no warning for mode 600 and 400, a missing file and a folder', () {
      warnIfOthersHaveAccess(fileWith('a', '600').path, 'key');
      warnIfOthersHaveAccess(fileWith('b', '400').path, 'key');
      warnIfOthersHaveAccess('${dir.path}/missing', 'key');
      final folder = Directory('${dir.path}/folder')..createSync();
      expect(Process.runSync('chmod', ['755', folder.path]).exitCode, 0);
      warnIfOthersHaveAccess(folder.path, 'key');
      expect(warnings, isEmpty);
    });

    test('in an MCP server: without the path', () {
      keyFileWarningNamesPath = false;
      warnIfOthersHaveAccess(fileWith('a', '644').path, 'key');
      expect(warnings, [
        'WARNING: Other users of this computer have access to the key. '
            'Run: chmod 600 on that file',
      ]);
    });
  });

  test('loadSshKeyMap warns once and reads the key map', () {
    final map = fileWith('map.json', '644',
        content: '{"version": 1, "nodes": {"a": {"unavailable": "x"}}}');
    expect(loadSshKeyMap(map.path).nodes.keys, ['a']);
    loadSshKeyMap(map.path);
    expect(warnings, [
      'WARNING: Other users of this computer have access to the key map '
          "(SSH_KEY_MAP_PATH). Run: chmod 600 '${map.path}'",
    ]);
  });

  test('a login with dartssh2 and the ssh command warn once, together',
      () async {
    final key = fileWith('ssh/k', '644', content: 'not a key');
    final node = ClusterNode('web-1', '192.0.2.1', 1, 'k');
    await expectLater(
        identitiesOf(dir, node), throwsA(isA<NodeKeyFileException>()));
    await sshCommand(dir, node);
    expect(warnings, [
      'WARNING: Other users of this computer have access to the SSH key file '
          'of machine "web-1". Run: chmod 600 \'${key.path}\'',
    ]);
  });

  test('the ssh command alone warns', () async {
    fileWith('ssh/k', '644');
    await sshCommand(dir, ClusterNode('web-1', '192.0.2.1', 1, 'k'));
    expect(warnings, hasLength(1));
  });
}
