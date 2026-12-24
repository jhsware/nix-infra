// The limits of the MCP tool `file-upload` (docs/design/ssh_agent_keys.md
// §9, docs/SECURITY.md "File Upload"): local paths inside the project folder
// only, no files that hold keys or passwords, and on the node only the
// upload root. Tested here:
// - the rule (resolveProjectPath of bin/mcp_server/utils/project_path.dart),
//   with a temporary project folder and folders outside it; more of it in
//   project_path_test.dart;
// - the check phase of the tool (uploadPlan): every entry of a folder;
// - the tool (FileUpload.callback) with a fake provider and no network: a
//   refused path does not even look up a machine;
// - uploads over SFTP to a local `sshd` (skipped when `ssh-keygen` or
//   `sshd` cannot be found), also with symbolic links on the node. The tool
//   itself connects to port 22 only, so these tests drive the upload part
//   (openRemoteFolder, sendUploadPlan) on their own client.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../bin/mcp_server/file_upload.dart';
import '../../bin/mcp_server/utils/project_path.dart';
import '../../bin/mcp_server/utils/remote_path.dart';
import '../support/ssh_test_env.dart';

const _timeout = Duration(seconds: 10);

/// The form of a private key, with no key in it.
const _pemKey = '-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n';

String textOf(CallToolResult result) =>
    (result.content.first as TextContent).text;

/// A provider that lists [nodes] and counts the calls of [getServers].
class _CountingProvider implements InfrastructureProvider {
  _CountingProvider(this.nodes);

  final List<ClusterNode> nodes;
  int getServersCalls = 0;

  @override
  Future<Iterable<ClusterNode>> getServers({List<String>? only}) async {
    getServersCalls++;
    return nodes.where((n) => only == null || only.contains(n.name));
  }

  @override
  String get providerName => 'Counting';

  @override
  bool get supportsCreateServer => false;

  @override
  bool get supportsAddSshKey => false;

  @override
  bool get supportsDestroyServer => false;

  @override
  bool get supportsPlacementGroups => false;

  @override
  Future<void> createServer(String name, String machineType, String location,
          String sshKeyName, int? placementGroupId) =>
      throw UnsupportedError('not in this test');

  @override
  Future<void> destroyServer(int id) =>
      throw UnsupportedError('not in this test');

  @override
  Future<String?> getIpAddr(String name) async => null;

  @override
  Future<void> addSshKeyToCloudProvider(
      Directory workingDir, String keyName) async {}

  @override
  Future<void> removeSshKeyFromCloudProvider(
      Directory workingDir, String keyName) async {}
}

void main() {
  // base/
  //   proj/        the project folder
  //   proj2/       named like the project plus a suffix (string prefix trap)
  //   outside/     a folder outside the project
  //   outside.txt
  late Directory base;
  late Directory project;
  late Directory outside;
  late Directory trap;
  late String projectReal;

  String inProject(String relative) => p.join(project.path, relative);

  void write(String path, [String content = 'x']) => File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  void link(String path, String target) =>
      Link(path).createSync(target, recursive: true);

  setUp(() {
    base = Directory.systemTemp.createTempSync('nix_infra_file_upload_');
    project = Directory(p.join(base.path, 'proj'))..createSync();
    outside = Directory(p.join(base.path, 'outside'))..createSync();
    trap = Directory(p.join(base.path, 'proj2'))..createSync();

    write(inProject('file.txt'), 'file');
    write(inProject('sub/file.txt'), 'sub file');
    write(inProject('sub/.git/config'));
    write(inProject('modules/ssh/config.nix'));
    write(inProject('.env'), 'SECRET=1');
    write(inProject('ssh/test-key'));
    write(inProject('secrets/token'));
    write(inProject('ca/node.crt'));
    write(p.join(base.path, 'outside.txt'));
    write(p.join(outside.path, 'outside.txt'));
    write(p.join(trap.path, 'file.txt'));

    link(inProject('link-in'), 'file.txt');
    link(inProject('link-out'), p.join(outside.path, 'outside.txt'));
    link(inProject('dir-out'), outside.path);
    link(inProject('trap-link'), trap.path);
    link(inProject('env-link'), '.env');
    link(inProject('key-link'), 'ssh/test-key');
    link(inProject('broken-link'), 'no-such-file');

    // On macOS the temporary folder is below a link (/var -> /private/var).
    projectReal = project.resolveSymbolicLinksSync();
  });

  tearDown(() {
    if (base.existsSync()) base.deleteSync(recursive: true);
  });

  /// The paths of the folders outside the project, as given and real: no
  /// error text may hold them.
  List<String> outsidePaths() => [
        outside.path,
        outside.resolveSymbolicLinksSync(),
        trap.path,
        trap.resolveSymbolicLinksSync(),
      ];

  void expectNoOutsidePath(String text) {
    for (final path in outsidePaths()) {
      expect(text, isNot(contains(path)));
    }
  }

  group('resolveProjectPath', () {
    /// The reason why the rule refuses [input].
    String reasonFor(String input, {Directory? projectDir}) {
      try {
        resolveProjectPath(projectDir ?? project, input);
      } on ProjectPathException catch (e) {
        return e.message;
      }
      fail('"$input" is allowed');
    }

    for (final (input, real) in [
      ('file.txt', 'file.txt'),
      ('sub/file.txt', 'sub/file.txt'),
      ('sub', 'sub'),
      ('sub/', 'sub'),
      (' file.txt ', 'file.txt'),
      ('link-in', 'file.txt'),
      // Only the folders at the top of the project are refused.
      ('modules/ssh/config.nix', 'modules/ssh/config.nix'),
    ]) {
      test('allows "$input"', () {
        expect(resolveProjectPath(project, input), p.join(projectReal, real));
      });
    }

    test('allows a path of a project folder reached through a link', () {
      final viaLink = Link(p.join(base.path, 'proj-link'))
        ..createSync(project.path);
      expect(resolveProjectPath(Directory(viaLink.path), 'sub/file.txt'),
          p.join(projectReal, 'sub/file.txt'));
    });

    const absolute = 'No absolute paths allowed';
    const hidden = 'No hidden files or directories allowed';
    const notFound = 'Local path not found';
    const outsideText = 'Path is outside the project folder';
    const protected = 'No files from ssh/, secrets/ or ca/ allowed';

    for (final (input, reason) in [
      ('', 'Empty local path'),
      ('  ', 'Empty local path'),
      ('/etc/hosts', '$absolute: /etc/hosts'),
      ('../outside.txt', '$hidden: ../outside.txt'),
      ('sub/../../outside.txt', '$hidden: sub/../../outside.txt'),
      ('./file.txt', '$hidden: ./file.txt'),
      ('.env', '$hidden: .env'),
      ('sub/.git/config', '$hidden: sub/.git/config'),
      ('missing.txt', '$notFound: missing.txt'),
      // A tilde is not expanded: it is a folder name in the project.
      ('~/file.txt', '$notFound: ~/file.txt'),
      ('broken-link', '$notFound: broken-link'),
      ('link-out', '$outsideText: link-out'),
      ('dir-out', '$outsideText: dir-out'),
      ('dir-out/outside.txt', '$outsideText: dir-out/outside.txt'),
      ('trap-link', '$outsideText: trap-link'),
      ('trap-link/file.txt', '$outsideText: trap-link/file.txt'),
      // A link inside the project to a hidden file or into ssh/.
      ('env-link', '$hidden: env-link'),
      ('key-link', '$protected: key-link'),
      ('ssh', '$protected: ssh'),
      ('ssh/test-key', '$protected: ssh/test-key'),
      ('ssh/missing', '$protected: ssh/missing'),
      ('secrets/token', '$protected: secrets/token'),
    ]) {
      test('refuses "$input": $reason', () {
        final text = reasonFor(input);
        expect(text, reason);
        expectNoOutsidePath(text);
      });
    }

    test('refuses the absolute path of a file inside the project', () {
      final input = inProject('file.txt');
      expect(reasonFor(input), '$absolute: $input');
    });

    // In any letter case, also on a file system that does not ignore it,
    // where `SSH/` is another folder.
    for (final input in ['SSH/test-key', 'Ssh', 'SECRETS/token', 'Ca/x']) {
      test('refuses "$input", a case variant of a refused folder', () {
        expect(reasonFor(input), '$protected: $input');
      });
    }
  });

  group('uploadPlan', () {
    /// An entry as text: a folder ends with `/`.
    String entry(UploadEntry e) =>
        e.isFolder ? '${e.remoteRelPath}/' : e.remoteRelPath;

    test('a file and a folder: the layout of before, hidden entries skipped',
        () {
      write(inProject('sub/deeper/x.txt'));
      final plan = uploadPlan(project, ['file.txt', ' sub ']);
      expect(plan.map(entry), [
        'file.txt',
        'sub/',
        // The order of a folder listing is the order of the system.
        ...plan.skip(2).take(2).map(entry),
        'sub/deeper/x.txt',
      ]);
      expect(plan.skip(2).take(2).map(entry),
          unorderedEquals(['sub/file.txt', 'sub/deeper/']));
      expect(
          {
            for (final e in plan.where((e) => !e.isFolder))
              e.remoteRelPath: e.localPath
          },
          {
            'file.txt': p.join(projectReal, 'file.txt'),
            'sub/file.txt': p.join(projectReal, 'sub/file.txt'),
            'sub/deeper/x.txt': p.join(projectReal, 'sub/deeper/x.txt'),
          });
    });

    test('a link inside the project: its name, the real path of its target',
        () {
      link(inProject('links/to-file'), '../file.txt');
      link(inProject('links/to-sub'), '../sub');
      final plan = uploadPlan(project, ['links', 'link-in']);
      expect(plan.first.remoteRelPath, 'links');
      expect(
          {
            for (final e in plan)
              entry(e): e.localPath == null
                  ? null
                  : p.relative(e.localPath!, from: projectReal)
          },
          {
            'links/': null,
            'link-in': 'file.txt',
            'links/to-file': 'file.txt',
            'links/to-sub/': null,
            'links/to-sub/file.txt': 'sub/file.txt',
          });
    });

    test('empty items are left out; no item at all is refused', () {
      expect(uploadPlan(project, ['file.txt', '', ' ']).map(entry),
          ['file.txt']);
      expect(
          () => uploadPlan(project, ['', ' ']),
          throwsA(isA<ProjectPathException>()
              .having((e) => e.message, 'message', 'No local path given')));
    });

    test('one refused path refuses the whole call', () {
      expect(
          () => uploadPlan(project, ['file.txt', 'sub', 'link-out']),
          throwsA(isA<ProjectPathException>().having((e) => e.message,
              'message', 'Path is outside the project folder: link-out')));
    });

    for (final (what, setUpFolder, reason) in [
      (
        'a link to a file outside the project',
        () => link(inProject('f/out'), p.join(outside.path, 'outside.txt')),
        'Path is outside the project folder: f/out'
      ),
      (
        'a link to a folder outside the project',
        () => link(inProject('f/out'), outside.path),
        'Path is outside the project folder: f/out'
      ),
      (
        'a link to the folder named like the project plus a suffix',
        () => link(inProject('f/out'), trap.path),
        'Path is outside the project folder: f/out'
      ),
      (
        'a link to a hidden file of the project',
        () => link(inProject('f/env'), '../.env'),
        'No hidden files or directories allowed: f/env'
      ),
      (
        'a link into ssh/',
        () => link(inProject('f/key'), '../ssh/test-key'),
        'No files from ssh/, secrets/ or ca/ allowed: f/key'
      ),
      (
        'a link into secrets/',
        () => link(inProject('f/s'), '../secrets'),
        'No files from ssh/, secrets/ or ca/ allowed: f/s'
      ),
      (
        'a link to ca/',
        () => link(inProject('f/c'), '../ca'),
        'No files from ssh/, secrets/ or ca/ allowed: f/c'
      ),
      (
        'an env file',
        () => write(inProject('f/prod.env')),
        'No server list, env file or key file allowed: f/prod.env'
      ),
      (
        'a link to a key file',
        () {
          write(inProject('tls/node.key'));
          link(inProject('f/notes.txt'), '../tls/node.key');
        },
        'No server list, env file or key file allowed: f/notes.txt'
      ),
      (
        'a file with a private key in it',
        () => write(inProject('f/g/notes.txt'), _pemKey),
        'No file with a private key in it allowed: f/g/notes.txt'
      ),
      (
        'a broken link',
        () => link(inProject('f/broken'), 'no-such-file'),
        'Local path not found: f/broken'
      ),
      (
        'a link to the folder itself',
        () => link(inProject('f/self'), '.'),
        'Symbolic link loop: f/self'
      ),
      (
        'a link to a folder above it',
        () => link(inProject('f/g/up'), '..'),
        'Symbolic link loop: f/g/up'
      ),
    ]) {
      test('a folder with $what refuses the whole call', () {
        write(inProject('f/a.txt'));
        setUpFolder();
        expect(
            () => uploadPlan(project, ['file.txt', 'f']),
            throwsA(isA<ProjectPathException>()
                .having((e) => e.message, 'message', reason)
                .having((e) => e.message, 'no outside path',
                    isNot(anyOf([for (final o in outsidePaths()) contains(o)])))));
      });
    }

    test('a link to the project folder: walked, refused, and it ends', () {
      link(inProject('f/root'), '../');
      // The project holds ssh/, links that leave it and f itself: one of
      // them refuses the call; which one depends on the order of the folder
      // listing.
      expect(() => uploadPlan(project, ['f']),
          throwsA(isA<ProjectPathException>()));
    });
  });

  group('FileUpload.callback', () {
    late _CountingProvider provider;
    late FileUpload upload;

    setUp(() {
      // web-1 on an address of TEST-NET-1 (RFC 5737), never reached: its key
      // file ssh/web-1 does not exist, so the key step fails first.
      provider =
          _CountingProvider([ClusterNode('web-1', '192.0.2.10', 1, 'web-1')]);
      upload = FileUpload(
          workingDir: project,
          sshKeyName: 'web-1',
          provider: provider,
          sshConnectTimeout: const Duration(seconds: 2));
    });

    Future<String> call(String localPath, {String? remotePath}) async =>
        textOf(await upload.callback(args: {
          'target': 'web-1',
          'local_path': localPath,
          'remote_path': ?remotePath,
        }));

    for (final (localPath, text) in [
      ('link-out', 'ERROR: Path is outside the project folder: link-out'),
      ('dir-out', 'ERROR: Path is outside the project folder: dir-out'),
      ('file.txt,/etc/hosts', 'ERROR: No absolute paths allowed: /etc/hosts'),
      (
        'file.txt, ../outside.txt',
        'ERROR: No hidden files or directories allowed: ../outside.txt'
      ),
      ('.env', 'ERROR: No hidden files or directories allowed: .env'),
      ('ssh/test-key', 'ERROR: No files from ssh/, secrets/ or ca/ allowed: '
          'ssh/test-key'),
      ('ca/node.crt', 'ERROR: No files from ssh/, secrets/ or ca/ allowed: '
          'ca/node.crt'),
      ('servers.yaml', 'ERROR: No server list, env file or key file allowed: '
          'servers.yaml'),
      ('sub/bundle.crt', 'ERROR: No file with a private key in it allowed: '
          'sub/bundle.crt'),
      ('missing.txt', 'ERROR: Local path not found: missing.txt'),
      // The current folder of the test process has a pubspec.yaml; the
      // project folder does not.
      ('pubspec.yaml', 'ERROR: Local path not found: pubspec.yaml'),
      ('', 'ERROR: No local path given'),
    ]) {
      test('refuses "$localPath" before a machine is looked up', () async {
        write(inProject('servers.yaml'));
        write(inProject('sub/bundle.crt'), _pemKey);
        final result = await call(localPath);
        expect(result, text);
        expectNoOutsidePath(result);
        expect(provider.getServersCalls, 0);
      });
    }

    for (final remotePath in [
      '/etc/nixos',
      '/',
      '/root',
      '/root/uploads-2',
      '/root/uploads/..',
      '/root/uploads/../../etc/nixos',
      'uploads',
      '~/uploads',
      '/root/uploads/a\nb',
    ]) {
      test('refuses remote_path ${jsonEncode(remotePath)} before a machine is '
          'looked up', () async {
        final result = await call('file.txt', remotePath: remotePath);
        expect(result, startsWith('ERROR: remote_path '));
        expect(provider.getServersCalls, 0);
      });
    }

    test('a file named by refusedFiles is refused', () async {
      write(inProject('sub/settings'), 'SECRET=1');
      final limited = FileUpload(
          workingDir: project,
          sshKeyName: 'web-1',
          provider: provider,
          refusedFiles: [inProject('sub/settings')]);
      for (final (localPath, shown) in [
        ('sub/settings', 'sub/settings'),
        ('sub', 'sub/settings'),
      ]) {
        expect(
            textOf(await limited.callback(
                args: {'target': 'web-1', 'local_path': localPath})),
            'ERROR: No server list, env file or key file allowed: $shown');
      }
      expect(provider.getServersCalls, 0);
    });

    test('the descriptions name the upload root in force', () {
      String remotePathText(FileUpload tool) =>
          tool.inputSchemaProperties['remote_path']['description'] as String;

      expect(upload.description, contains('/root/uploads'));
      expect(remotePathText(upload), contains('/root/uploads'));

      final other = FileUpload(
          workingDir: project,
          sshKeyName: 'web-1',
          provider: provider,
          uploadRoot: '/srv/files');
      for (final text in [other.description, remotePathText(other)]) {
        expect(text, contains('/srv/files'));
        expect(text, isNot(contains('/root/uploads')));
      }
    });

    test('another upload root replaces /root/uploads', () async {
      final other = FileUpload(
          workingDir: project,
          sshKeyName: 'web-1',
          provider: provider,
          uploadRoot: '/srv/files');
      Future<String> callOther(String remotePath) async =>
          textOf(await other.callback(args: {
            'target': 'web-1',
            'local_path': 'file.txt',
            'remote_path': remotePath,
          }));
      expect(await callOther('/root/uploads'), startsWith('ERROR: '));
      expect(provider.getServersCalls, 0);
      expect(await callOther('/srv/files/a'), startsWith('web-1: '));
      expect(provider.getServersCalls, 1);
    });

    test('a folder with a link that leaves the project: refused, no lookup',
        () async {
      write(inProject('f/a.txt'));
      link(inProject('f/out'), outside.path);
      expect(await call('f'),
          'ERROR: Path is outside the project folder: f/out');
      expect(provider.getServersCalls, 0);
    });

    test('an allowed path reaches the machine', () async {
      for (final remotePath in [null, '', '/root/uploads/a']) {
        expect(await call('sub/file.txt,sub', remotePath: remotePath),
            'web-1: ERROR - The SSH key file of machine "web-1" does not exist.');
      }
      expect(provider.getServersCalls, 3);
    });
  });

  group('an upload over SFTP to a local sshd', () {
    late SshdKeyFileTestEnv env;

    /// The upload root, a new folder for each test. On macOS its real path
    /// is another one (/tmp is a link), as when the operator names a link.
    late String uploadRoot;
    var count = 0;

    setUpAll(() async {
      env = await SshdKeyFileTestEnv.start();
      // env.dir is the project folder: ssh/test-key is its key file.
      File(p.join(env.dir.path, 'sub', 'file.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('hello over sftp\n');
      File(p.join(env.dir.path, 'sub', '.env')).writeAsStringSync('SECRET=1\n');
    });

    tearDownAll(() async => env.stop());

    setUp(() {
      uploadRoot = p.join(env.dir.path, 'remote-${count++}', 'uploads');
    });

    /// Uploads [inputs] as the tool does, after the login.
    Future<List<String>> uploadTo(String remotePath, List<String> inputs) async {
      final plan = uploadPlan(env.dir, inputs);
      final node = ClusterNode('local', '127.0.0.1', 1, 'test-key')
        ..username = env.user;
      final socket =
          await SSHSocket.connect('127.0.0.1', env.port, timeout: _timeout);
      final sshClient =
          await getSshClient(env.dir, node, socket, timeout: _timeout);
      SftpClient? sftp;
      try {
        sftp = await sshClient.sftp();
        final remote = await openRemoteFolder(
            sftp, uploadRoot, resolveRemotePath(uploadRoot, remotePath));
        return await sendUploadPlan(sftp, plan, remote.folder,
            realRoot: remote.root);
      } finally {
        await closeSshQuietly(sshClient, sftp: sftp);
      }
    }

    final leadsOut = throwsA(isA<RemotePathException>().having((e) => e.message,
        'message', contains('leads out of the upload root')));

    test('sub/file.txt and the folder sub, as file-upload sends them',
        () async {
      expect(await uploadTo('', ['sub/file.txt', 'sub']),
          ['file.txt', 'sub/file.txt']);
      expect(File(p.join(uploadRoot, 'file.txt')).readAsStringSync(),
          'hello over sftp\n');
      expect(File(p.join(uploadRoot, 'sub', 'file.txt')).readAsStringSync(),
          'hello over sftp\n');
      expect(File(p.join(uploadRoot, 'sub', '.env')).existsSync(), isFalse);
    });

    test('a folder below the upload root is made, and a file is replaced',
        () async {
      for (var i = 0; i < 2; i++) {
        expect(await uploadTo('$uploadRoot/a/b', ['sub/file.txt']),
            ['file.txt']);
      }
      expect(File(p.join(uploadRoot, 'a', 'b', 'file.txt')).readAsStringSync(),
          'hello over sftp\n');
    });

    // The node side: links that are there before the upload.
    late Directory system;

    void prepareNode() {
      Directory(uploadRoot).createSync(recursive: true);
      system = Directory(p.join(p.dirname(uploadRoot), 'system'))..createSync();
      write(p.join(system.path, 'file.txt'), 'system file');
    }

    void expectSystemUnchanged() {
      expect(system.listSync().map((e) => p.basename(e.path)), ['file.txt']);
      expect(File(p.join(system.path, 'file.txt')).readAsStringSync(),
          'system file');
    }

    test('remote_path through a link out of the upload root: nothing is made',
        () async {
      prepareNode();
      link(p.join(uploadRoot, 'out'), system.path);
      await expectLater(
          uploadTo('$uploadRoot/out', ['sub/file.txt']), leadsOut);
      await expectLater(
          uploadTo('$uploadRoot/out/new/deeper', ['sub/file.txt']), leadsOut);
      expectSystemUnchanged();
    });

    test('a link to a folder named like the upload root plus a suffix',
        () async {
      prepareNode();
      final trapFolder = Directory('$uploadRoot-2')..createSync();
      link(p.join(uploadRoot, 'out'), trapFolder.path);
      await expectLater(
          uploadTo('$uploadRoot/out', ['sub/file.txt']), leadsOut);
      expect(trapFolder.listSync(), isEmpty);
    });

    test('a folder of the upload that is a link on the node', () async {
      prepareNode();
      link(p.join(uploadRoot, 'sub'), system.path);
      await expectLater(uploadTo('', ['sub']), leadsOut);
      expectSystemUnchanged();
    });

    test('a file of the upload that is a link on the node', () async {
      prepareNode();
      link(p.join(uploadRoot, 'file.txt'), p.join(system.path, 'file.txt'));
      await expectLater(uploadTo('', ['sub/file.txt']), leadsOut);
      expectSystemUnchanged();
    });

    test('a broken link on the node does not make its target', () async {
      prepareNode();
      link(p.join(uploadRoot, 'file.txt'), p.join(system.path, 'new.txt'));
      await expectLater(uploadTo('', ['sub/file.txt']), leadsOut);
      expectSystemUnchanged();
    });

    test('a link that stays below the upload root is followed', () async {
      prepareNode();
      Directory(p.join(uploadRoot, 'real')).createSync();
      link(p.join(uploadRoot, 'alias'), 'real');
      await uploadTo('$uploadRoot/alias', ['sub/file.txt']);
      expect(File(p.join(uploadRoot, 'real', 'file.txt')).existsSync(), isTrue);
    });

    test('the upload root itself may be a link', () async {
      prepareNode();
      Directory(uploadRoot).deleteSync();
      final data = Directory(p.join(p.dirname(uploadRoot), 'data'))
        ..createSync();
      link(uploadRoot, data.path);
      await uploadTo('$uploadRoot/x', ['sub/file.txt']);
      expect(File(p.join(data.path, 'x', 'file.txt')).existsSync(), isTrue);
    });

    test('an upload root that is a link to / is refused', () async {
      prepareNode();
      Directory(uploadRoot).deleteSync();
      link(uploadRoot, '/');
      await expectLater(
          uploadTo('', ['sub/file.txt']), throwsA(isA<RemotePathException>()));
    });
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));
}
