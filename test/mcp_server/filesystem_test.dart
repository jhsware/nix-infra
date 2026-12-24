import 'dart:convert';
import 'dart:io';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:test/test.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:nix_infra/types.dart';
import '../../bin/mcp_server/filesystem.dart';

/// Mock provider for testing purposes
class MockProvider implements InfrastructureProvider {
  @override
  String get providerName => 'Mock';

  @override
  bool get supportsCreateServer => false;

  @override
  bool get supportsAddSshKey => false;

  @override
  bool get supportsDestroyServer => false;

  @override
  bool get supportsPlacementGroups => false;

  @override
  Future<Iterable<ClusterNode>> getServers({List<String>? only}) async => [];

  @override
  Future<void> createServer(
    String name,
    String machineType,
    String location,
    String sshKeyName,
    int? placementGroupId,
  ) async {
    throw UnsupportedError('Mock provider does not support creating servers');
  }

  @override
  Future<void> destroyServer(int id) async {
    throw UnsupportedError('Mock provider does not support destroying servers');
  }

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
  late Directory testDir;
  late FileSystem fs;
  final String testDirName = '_filesystem_test_temp';

  setUp(() async {
    // The current folder is the project folder of these tests
    testDir = Directory('${Directory.current.path}/$testDirName');
    if (await testDir.exists()) {
      await testDir.delete(recursive: true);
    }
    await testDir.create();

    // Create the FileSystem instance with testDir as allowed path
    fs = FileSystem(
      workingDir: Directory.current,
      sshKeyName: 'fake',
      provider: MockProvider(),
      allowedPaths: [testDir.path],
    );
  });

  tearDown(() async {
    // Clean up the test directory after each test
    if (await testDir.exists()) {
      await testDir.delete(recursive: true);
    }
  });

  group('FileSystem', () {
    group('listContent', () {
      test('lists files in directory', () async {
        // Create some test files
        await File('${testDir.path}/file1.txt').writeAsString('content1');
        await File('${testDir.path}/file2.txt').writeAsString('content2');

        final result = await fs.callback(
          args: {
            'operation': 'list-content',
            'path': testDirName,
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('file1.txt'));
        expect(text, contains('file2.txt'));
        expect(text, contains('type: file'));
      });

      test('lists directories and their contents recursively', () async {
        // Create nested structure
        await Directory('${testDir.path}/subdir').create();
        await File('${testDir.path}/root.txt').writeAsString('root');
        await File('${testDir.path}/subdir/nested.txt').writeAsString('nested');

        final result = await fs.callback(
          args: {
            'operation': 'list-content',
            'path': testDirName,
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('root.txt'));
        expect(text, contains('subdir'));
        expect(text, contains('nested.txt'));
      });

      test('omits hidden files', () async {
        await File('${testDir.path}/visible.txt').writeAsString('visible');
        await File('${testDir.path}/.hidden').writeAsString('hidden');

        final result = await fs.callback(
          args: {
            'operation': 'list-content',
            'path': testDirName,
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('visible.txt'));
        expect(text, isNot(contains('.hidden')));
      });

      test('returns error for non-existent directory', () async {
        final result = await fs.callback(
          args: {
            'operation': 'list-content',
            'path': '$testDirName/non_existent',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, 'Directory not found: $testDirName/non_existent');
      });

      test('rejects absolute paths', () async {
        final result = await fs.callback(
          args: {
            'operation': 'list-content',
            'path': '/absolute/path',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, 'No absolute paths allowed: /absolute/path');
      });

      test('rejects paths outside allowed directories', () async {
        // Create a directory outside allowed paths
        final outsideDir = Directory('${Directory.current.path}/_outside_test');
        await outsideDir.create();

        try {
          final result = await fs.callback(
            args: {
              'operation': 'list-content',
              'path': '_outside_test',
            },
          );

          final text = (result.content.first as TextContent).text;
          expect(text, contains('Not allowed for'));
        } finally {
          await outsideDir.delete(recursive: true);
        }
      });

      test('handles empty directory', () async {
        final result = await fs.callback(
          args: {
            'operation': 'list-content',
            'path': testDirName,
          },
        );

        final text = (result.content.first as TextContent).text;
        // Empty directory should return empty or whitespace-only string
        expect(text.trim(), isEmpty);
      });
    });

    group('readFile', () {
      test('reads file content with line numbers', () async {
        final testContent = 'Hello, World!\nThis is a test.';
        await File('${testDir.path}/test.txt').writeAsString(testContent);

        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': '$testDirName/test.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, 'L1: Hello, World!\nL2: This is a test.');
      });

      test('reads file with unicode content', () async {
        final testContent = 'Hej! 你好 🎉 émoji';
        await File('${testDir.path}/unicode.txt').writeAsString(testContent);

        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': '$testDirName/unicode.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, 'L1: Hej! 你好 🎉 émoji');
      });

      test('reads empty file', () async {
        await File('${testDir.path}/empty.txt').writeAsString('');

        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': '$testDirName/empty.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, '');
      });

      test('reads file in nested directory', () async {
        await Directory('${testDir.path}/sub/dir').create(recursive: true);
        await File('${testDir.path}/sub/dir/nested.txt')
            .writeAsString('nested content');

        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': '$testDirName/sub/dir/nested.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, 'L1: nested content');
      });

      test('returns error for non-existent file', () async {
        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': '$testDirName/non_existent.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, 'File not found: $testDirName/non_existent.txt');
      });

      test('rejects absolute paths', () async {
        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': '/absolute/path/file.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, 'No absolute paths allowed: /absolute/path/file.txt');
      });

      test('rejects hidden files', () async {
        await File('${testDir.path}/.hidden').writeAsString('hidden');

        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': '$testDirName/.hidden',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text,
            'No hidden files or directories allowed: $testDirName/.hidden');
      });

      test('rejects paths with hidden directories', () async {
        await Directory('${testDir.path}/.hidden_dir').create();
        await File('${testDir.path}/.hidden_dir/file.txt')
            .writeAsString('content');

        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': '$testDirName/.hidden_dir/file.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text,
            'No hidden files or directories allowed: $testDirName/.hidden_dir/file.txt');
      });

      test('rejects paths outside allowed directories', () async {
        final result = await fs.callback(
          args: {
            'operation': 'read-file',
            'path': 'some/other/path.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, 'Not allowed for: some/other/path.txt');
      });
    });

    group('readFiles', () {
      test('reads multiple files', () async {
        await File('${testDir.path}/file1.txt').writeAsString('Content 1');
        await File('${testDir.path}/file2.txt').writeAsString('Content 2');
        await File('${testDir.path}/file3.txt').writeAsString('Content 3');

        final result = await fs.callback(
          args: {
            'operation': 'read-files',
            'path':
                '$testDirName/file1.txt,$testDirName/file2.txt,$testDirName/file3.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('$testDirName/file1.txt:'));
        expect(text, contains('L1: Content 1'));
        expect(text, contains('$testDirName/file2.txt:'));
        expect(text, contains('L1: Content 2'));
        expect(text, contains('$testDirName/file3.txt:'));
        expect(text, contains('L1: Content 3'));
      });

      test('reads single file via read-files', () async {
        await File('${testDir.path}/single.txt')
            .writeAsString('Single content');

        final result = await fs.callback(
          args: {
            'operation': 'read-files',
            'path': '$testDirName/single.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('$testDirName/single.txt:'));
        expect(text, contains('L1: Single content'));
      });

      test('handles mix of existing and non-existing files', () async {
        await File('${testDir.path}/exists.txt').writeAsString('I exist');

        final result = await fs.callback(
          args: {
            'operation': 'read-files',
            'path': '$testDirName/exists.txt,$testDirName/not_exists.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('$testDirName/exists.txt:'));
        expect(text, contains('L1: I exist'));
        expect(text, contains('File not found: $testDirName/not_exists.txt'));
      });

      test('reports error for each absolute path', () async {
        final result = await fs.callback(
          args: {
            'operation': 'read-files',
            'path': '/absolute/path1.txt,/absolute/path2.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(
            text, contains('No absolute paths allowed: /absolute/path1.txt'));
        expect(
            text, contains('No absolute paths allowed: /absolute/path2.txt'));
      });

      test('reports error for hidden files in list', () async {
        await File('${testDir.path}/visible.txt').writeAsString('visible');
        await File('${testDir.path}/.hidden').writeAsString('hidden');

        final result = await fs.callback(
          args: {
            'operation': 'read-files',
            'path': '$testDirName/visible.txt,$testDirName/.hidden',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('$testDirName/visible.txt:'));
        expect(text, contains('visible'));
        expect(
            text,
            contains(
                'No hidden files or directories allowed: $testDirName/.hidden'));
      });

      test('reports error for paths outside allowed directories', () async {
        await File('${testDir.path}/allowed.txt').writeAsString('allowed');

        final result = await fs.callback(
          args: {
            'operation': 'read-files',
            'path': '$testDirName/allowed.txt,outside/path.txt',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('$testDirName/allowed.txt:'));
        expect(text, contains('L1: allowed'));
        expect(text, contains('Not allowed for: outside/path.txt'));
      });
    });

    group('searchText', () {
      test('finds simple text pattern', () async {
        await File('${testDir.path}/file1.txt').writeAsString('''
Line one
Line two with target word
Line three
''');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'target',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches, isNotEmpty);
        expect(matches.length, 1);
        expect(matches[0]['file'], contains('file1.txt'));
        expect(matches[0]['line'], 2);
        expect(matches[0]['content'], contains('target'));
      });

      test('a pattern that starts with "-" is not an option of grep', () async {
        await File('${testDir.path}/file1.txt')
            .writeAsString('one\nwith --include=x here\n');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': '--include=x',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;
        expect(matches.single['line'], 2);
      });

      test('finds multiple matches in single file', () async {
        await File('${testDir.path}/multi.txt').writeAsString('''
First match here
No hit here
Second match here
Third match here
''');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'match',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 3);
      });

      test('finds matches across multiple files', () async {
        await File('${testDir.path}/a.txt').writeAsString('match in file a');
        await File('${testDir.path}/b.txt').writeAsString('match in file b');
        await File('${testDir.path}/c.txt').writeAsString('no hit here');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'match',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 2);

        final files = matches.map((m) => m['file']).toList();
        expect(files.any((f) => f.contains('a.txt')), isTrue);
        expect(files.any((f) => f.contains('b.txt')), isTrue);
      });

      test('searches recursively in subdirectories', () async {
        await Directory('${testDir.path}/sub/deep').create(recursive: true);
        await File('${testDir.path}/root.txt').writeAsString('match at root');
        await File('${testDir.path}/sub/middle.txt')
            .writeAsString('match in middle');
        await File('${testDir.path}/sub/deep/bottom.txt')
            .writeAsString('match at bottom');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'match',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 3);
      });

      test('supports regex patterns', () async {
        await File('${testDir.path}/regex.txt').writeAsString('''
foo123bar
foo456bar
fooxyzbar
foobar
''');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'foo[0-9]+bar',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 2);
      });

      test('supports case-insensitive search', () async {
        await File('${testDir.path}/case.txt').writeAsString('''
HELLO world
hello WORLD
HeLLo WoRLd
goodbye
''');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'hello',
            'case-sensitive': false,
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 3);
      });

      test('case-sensitive by default', () async {
        await File('${testDir.path}/case.txt').writeAsString('''
HELLO
hello
Hello
''');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'hello',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 1);
      });

      test('filters by file pattern', () async {
        await File('${testDir.path}/code.dart').writeAsString('match in dart');
        await File('${testDir.path}/code.txt').writeAsString('match in txt');
        await File('${testDir.path}/code.js').writeAsString('match in js');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'match',
            'file-pattern': '*.dart',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 1);
        expect(matches[0]['file'], contains('.dart'));
      });

      test('returns empty array when no matches', () async {
        await File('${testDir.path}/file.txt').writeAsString('no hits here');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'nonexistent',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches, isEmpty);
      });

      test('skips hidden files', () async {
        await File('${testDir.path}/visible.txt')
            .writeAsString('match visible');
        await File('${testDir.path}/.hidden').writeAsString('match hidden');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'match',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 1);
        expect(matches[0]['file'], contains('visible.txt'));
      });

      test('skips hidden directories', () async {
        await Directory('${testDir.path}/.hidden_dir').create();
        await File('${testDir.path}/visible.txt')
            .writeAsString('match visible');
        await File('${testDir.path}/.hidden_dir/file.txt')
            .writeAsString('match hidden');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'match',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 1);
        expect(matches[0]['file'], contains('visible.txt'));
      });

      test('returns error when pattern is missing', () async {
        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('Error'));
        expect(text, contains('pattern is required'));
      });

      test('returns error when pattern is empty', () async {
        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': '',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('Error'));
        expect(text, contains('pattern is required'));
      });

      test('returns error for invalid regex pattern', () async {
        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': '[invalid',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('Error'));
        expect(text, contains('Invalid regex'));
      });

      test('rejects absolute paths', () async {
        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': '/absolute/path',
            'pattern': 'test',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('Error'));
        expect(text, contains('No absolute paths allowed'));
      });

      test('rejects hidden directory paths', () async {
        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': '$testDirName/.hidden',
            'pattern': 'test',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('Error'));
        expect(text, contains('No hidden files or directories allowed'));
      });

      test('rejects paths outside allowed directories', () async {
        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': 'some/other/path',
            'pattern': 'test',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('Error'));
        expect(text, contains('Not allowed for'));
      });

      test('returns error for non-existent directory', () async {
        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': '$testDirName/nonexistent',
            'pattern': 'test',
          },
        );

        final text = (result.content.first as TextContent).text;
        expect(text, contains('Error'));
        expect(text, contains('Directory not found'));
      });

      test('returns correct line numbers', () async {
        await File('${testDir.path}/lines.txt').writeAsString('''
Line 1
Line 2
Target on line 3
Line 4
Another target on line 5
Line 6
''');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'target',
            'case-sensitive': false,
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 2);

        // Sort by line number for consistent testing
        matches.sort((a, b) => (a['line'] as int).compareTo(b['line'] as int));

        expect(matches[0]['line'], 3);
        expect(matches[1]['line'], 5);
      });

      test('handles unicode content', () async {
        await File('${testDir.path}/unicode.txt').writeAsString('''
Hello 你好
World 世界
Match 匹配
''');

        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': '匹配',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches.length, 1);
        expect(matches[0]['content'], contains('匹配'));
      });

      test('handles empty directory', () async {
        final result = await fs.callback(
          args: {
            'operation': 'search-text',
            'path': testDirName,
            'pattern': 'anything',
          },
        );

        final text = (result.content.first as TextContent).text;
        final matches = jsonDecode(text) as List;

        expect(matches, isEmpty);
      });
    });

    group('default path handling', () {
      test('uses current directory as default path for list-content', () async {
        // This test verifies that when path is not provided, it defaults to '.'
        // But since '.' resolves to Directory.current which may not be in allowedPaths,
        // we need to set up allowedPaths to include it
        final fsWithCurrentAllowed = FileSystem(
          workingDir: Directory.current,
          sshKeyName: 'fake',
          provider: MockProvider(),
          allowedPaths: [Directory.current.path],
        );

        final result = await fsWithCurrentAllowed.callback(
          args: {'operation': 'list-content'},
        );

        final text = (result.content.first as TextContent).text;
        // Should not return "Directory not found" since current dir exists
        expect(text, isNot('Directory not found: .'));
      });
    });
  });

  // A project folder that is not the current folder of the process, with the
  // allowed folder modules/ and the allowed file flake.nix.
  group('a project folder elsewhere', () {
    late Directory base;
    late Directory project;

    void write(String relative, String content) =>
        File('${project.path}/$relative')
          ..createSync(recursive: true)
          ..writeAsStringSync(content);

    void link(String relative, String target) =>
        Link('${project.path}/$relative').createSync(target, recursive: true);

    setUp(() {
      base = Directory.systemTemp.createTempSync('nix_infra_filesystem_');
      project = Directory('${base.path}/proj')..createSync();
      write('modules/a.nix', 'needle in a\n');
      write('modules/sub/b.nix', 'needle in b\n');
      write('modules/.hidden/c.nix', 'needle hidden\n');
      write('modules/node.key', 'needle in a key file\n');
      write('modules/settings', 'needle in the env file\n');
      write('modules/bundle.crt',
          'needle\n-----BEGIN PRIVATE KEY-----\nAAAA\n');
      write('modules-private/p.nix', 'needle private\n');
      write('app_modules/d.nix', 'needle in d\n');
      write('ca/node.txt', 'needle in ca\n');
      write('flake.nix', 'needle in flake\n');
      File('${base.path}/outside.nix').writeAsStringSync('needle outside\n');

      link('modules/link-a.nix', 'a.nix');
      link('modules/link-ca', '../ca');
      link('modules/link-ca.nix', '../ca/node.txt');
      link('modules/link-private', '../modules-private');
      link('modules/link-out.nix', '../../outside.nix');
      link('modules/link-hidden', '.hidden');
      link('modules/link-key.nix', 'node.key');
      link('modules/link-settings.nix', 'settings');
      link('modules/link-broken', 'missing');
      link('modules/sub/up', '..');
    });

    tearDown(() => base.deleteSync(recursive: true));

    Future<String> call(String operation, String path,
        {Map<String, dynamic> more = const {}}) async {
      final tool = FileSystem(
        workingDir: project,
        sshKeyName: 'fake',
        provider: MockProvider(),
        allowedPaths: [
          '${project.path}/modules',
          '${project.path}/missing_folder',
          '${project.path}/flake.nix',
        ],
        refusedFiles: ['${project.path}/modules/settings'],
      );
      final result = await tool
          .callback(args: {'operation': operation, 'path': path, ...more});
      return (result.content.first as TextContent).text;
    }

    Future<List<String>> search(String path, String pattern) async {
      final text =
          await call('search-text', path, more: {'pattern': pattern});
      return [
        for (final match in jsonDecode(text) as List)
          '${match['file']}:${match['line']}'
      ];
    }

    test('read-file: paths are counted from the project folder', () async {
      expect(await call('read-file', 'modules/a.nix'), 'L1: needle in a\nL2: ');
      expect(await call('read-file', 'flake.nix'), 'L1: needle in flake\nL2: ');
      expect(await call('read-file', 'modules/link-a.nix'),
          'L1: needle in a\nL2: ');
    });

    for (final (path, message) in [
      ('modules-private/p.nix', 'Not allowed for'),
      ('ca/node.txt', 'Not allowed for'),
      ('app_modules/d.nix', 'Not allowed for'),
      ('modules/link-private/p.nix', 'Not allowed for'),
      ('modules/link-ca.nix', 'No files from ssh/, secrets/ or ca/ allowed'),
      ('modules/link-ca/node.txt',
          'No files from ssh/, secrets/ or ca/ allowed'),
      ('modules/link-out.nix', 'Path is outside the project folder'),
      ('modules/link-hidden/c.nix', 'No hidden files or directories allowed'),
      ('modules/../ca/node.txt', 'No hidden files or directories allowed'),
      ('modules/node.key', 'No server list, env file or key file allowed'),
      ('modules/link-key.nix', 'No server list, env file or key file allowed'),
      ('modules/settings', 'No server list, env file or key file allowed'),
      ('modules/link-settings.nix',
          'No server list, env file or key file allowed'),
      ('modules/bundle.crt', 'No file with a private key in it allowed'),
      ('modules/link-broken', 'Local path not found'),
      ('modules/sub', 'File not found'),
    ]) {
      test('read-file and read-files refuse $path', () async {
        expect(await call('read-file', path), '$message: $path');
        expect(await call('read-files', '$path,modules/a.nix'),
            '$message: $path\nmodules/a.nix:\nL1: needle in a\nL2: ');
      });
    }

    test('list-content: relative paths, no refused entry, no end in a link up',
        () async {
      final lines = (await call('list-content', 'modules')).split('\n');
      expect(
          lines.map((l) => l.split(' -- ').first),
          unorderedEquals([
            'modules/a.nix',
            'modules/sub',
            'modules/link-a.nix',
            'modules/bundle.crt',
            'modules/sub/b.nix',
            'modules/sub/up',
          ]));
      expect(lines, contains('modules/a.nix -- size: 12; type: file'));
    });

    for (final (path, message) in [
      ('.', 'Not allowed for'),
      ('ca', 'Not allowed for'),
      ('modules-private', 'Not allowed for'),
      ('modules/link-private', 'Not allowed for'),
      ('modules/link-ca', 'No files from ssh/, secrets/ or ca/ allowed'),
      ('modules/.hidden', 'No hidden files or directories allowed'),
      ('modules/link-hidden', 'No hidden files or directories allowed'),
      ('flake.nix', 'Directory not found'),
    ]) {
      test('list-content and search-text refuse $path', () async {
        expect(await call('list-content', path), '$message: $path');
        expect(
            await call('search-text', path, more: {'pattern': 'needle'}),
            'Error: $message: $path');
      });
    }

    // The second pattern is one that `grep -E` does not know, so that the
    // search in Dart runs.
    for (final pattern in ['needle', r'needle[^]']) {
      test('search-text finds "$pattern" only in files that may be read',
          () async {
        expect(await search('modules', pattern),
            unorderedEquals(['modules/a.nix:1', 'modules/sub/b.nix:1']));
        expect(await search('modules/sub', pattern), ['modules/sub/b.nix:1']);
      });
    }

    test('search-text: a pattern that looks like an option of grep is text',
        () async {
      write('modules/options.txt', 'x\n-f/etc/passwd\n--help\n');
      expect(await search('modules', '-f/etc/passwd'),
          ['modules/options.txt:2']);
      expect(await search('modules', '--help'), ['modules/options.txt:3']);
    });

    test('search-text: a file name with a colon', () async {
      write('modules/a:1:b.txt', 'colon\n');
      expect(await search('modules', 'colon'), ['modules/a:1:b.txt:1']);
    });
  });
}
