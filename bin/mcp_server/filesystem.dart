import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:mcp_dart/mcp_dart.dart';
import 'mcp_tool.dart';
import 'utils/call_log.dart';
import 'utils/line_endings.dart';
import 'utils/project_path.dart';

class FileSystem extends McpTool {
  static const description = 'Read configuration of cluster project. '
      'Files that hold keys or passwords, and symbolic links that leave the '
      'allowed folders, are refused and left out of lists and searches.';

  static const Map<String, dynamic> inputSchemaProperties = {
    'operation': {
      'type': 'string',
      'description':
          'list-content -- recursively list configuration files and directories in cluster project'
              'read-file -- read the content of a file at given path'
              'read-files -- read the content of several files provided as comma separated list of paths'
              'search-text -- recursively search for text pattern (regex) in files and return matches as JSON',
      'enum': [
        'list-content',
        'read-file',
        'read-files',
        'search-text',
      ],
    },
    'path': {
      'type': 'string',
      'description':
          'Relative path to file or directory, comma separated list if applicable'
    },
    'pattern': {
      'type': 'string',
      'description':
          'Regex pattern to search for (required for search-text operation)'
    },
    'file-pattern': {
      'type': 'string',
      'description':
          'Optional glob pattern to filter files (e.g., "*.dart", "*.nix"). Default: all files'
    },
    'case-sensitive': {
      'type': 'boolean',
      'description': 'Whether search is case-sensitive. Default: true'
    },
  };

  /// Absolute paths of the folders and files of the project that the tool
  /// may read.
  final List<String> allowedPaths;

  /// Files that are refused under any name, see [checkProjectEntry].
  final List<String> refusedFiles;

  FileSystem({
    required super.workingDir,
    required super.sshKeyName,
    required super.provider,
    required this.allowedPaths,
    this.refusedFiles = const [],
  });

  AllowedProjectPaths get _project =>
      AllowedProjectPaths(workingDir, allowedPaths, refusedFiles: refusedFiles);

  @override
  Future<CallToolResult> callback({args, extra}) async {
    final operation = args!['operation'];
    final path = args['path'] ?? '.';

    String result = 'No operation specified';

    switch (operation) {
      case 'list-content':
        result = await listContent(path: path);
        break;
      case 'read-file':
        result = await readFile(path: path);
        break;
      case 'read-files':
        result = await readFiles(paths: path.split(','));
        break;
      case 'search-text':
        final pattern = args['pattern'];
        final filePattern = args['file-pattern'];
        final caseSensitive = args['case-sensitive'] ?? true;
        result = await searchText(
          path: path,
          pattern: pattern,
          filePattern: filePattern,
          caseSensitive: caseSensitive,
        );
        break;
      default:
        reportError();
    }

    return CallToolResult.fromContent(
      content: [
        TextContent(
          text: result,
        ),
      ],
    );
  }

  /// Lists the folder [path] and the folders in it, breadth first. Hidden
  /// entries and entries that the rule of utils/project_path.dart refuses
  /// (such as a symbolic link that leaves the allowed folders) are left out.
  Future<String> listContent({required String path}) async {
    final project = _project;
    final String realPath;
    try {
      realPath = project.resolve(path);
    } on ProjectPathException catch (e) {
      e.report();
      return e.message;
    }
    if (!FileSystemEntity.isDirectorySync(realPath)) {
      reportError();
      return 'Directory not found: $path';
    }

    final outp = <String>[];
    final queue = [
      (real: realPath, shown: _shownPath(path), ancestors: const <String>[]),
    ];
    while (queue.isNotEmpty) {
      final folder = queue.removeAt(0);
      final inside = [...folder.ancestors, folder.real];

      await for (final entry
          in Directory(folder.real).list(followLinks: false)) {
        final name = p.basename(entry.path);
        if (name.startsWith('.')) continue;
        final shown = _joinShown(folder.shown, name);

        final String real;
        try {
          real = project.checkEntry(entry.path, shown);
        } on ProjectPathException {
          continue;
        }
        final s = await FileStat.stat(real);
        outp.add('$shown -- size: ${s.size}; type: ${s.type}');
        // Not into a symbolic link to a folder above it: that has no end.
        if (s.type == FileSystemEntityType.directory &&
            !inside.contains(real)) {
          queue.add((real: real, shown: shown, ancestors: inside));
        }
      }
    }
    return outp.join('\n');
  }

  Future<String> readFile({required String path}) async {
    try {
      return await _readWithLineNumbers(path);
    } on ProjectPathException catch (e) {
      e.report();
      return e.message;
    }
  }

  Future<String> readFiles({required List<String> paths}) async {
    final List<String> outp = [];

    for (final path in paths) {
      try {
        final content = await _readWithLineNumbers(path);
        outp.addAll(['$path:', content]);
      } on ProjectPathException catch (e) {
        e.report();
        outp.add(e.message);
      }
    }

    return outp.join('\n');
  }

  /// The content of the file [path]. Throws a [ProjectPathException] when
  /// it may not be read or does not exist.
  Future<String> _readWithLineNumbers(String path) async {
    final file = File(_project.resolve(path));
    if (!await file.exists()) {
      throw ProjectPathException('File not found: $path', isRefusal: false);
    }
    checkNoPrivateKey(file.path, path);
    return addLineNumbers(normalizeLineEndings(await file.readAsString()));
  }

  /// Search for text pattern recursively in files.
  ///
  /// Uses `grep` command for maximum performance. Falls back to Dart
  /// implementation if grep is not available, or does not know the pattern.
  ///
  /// Lines of a file that `read-file` would refuse are left out.
  ///
  /// Returns JSON array of matches:
  /// ```json
  /// [
  ///   {"file": "path/to/file.dart", "line": 42, "content": "matching line content"},
  ///   ...
  /// ]
  /// ```
  Future<String> searchText({
    required String path,
    required String? pattern,
    String? filePattern,
    bool caseSensitive = true,
  }) async {
    // Validate inputs
    if (pattern == null || pattern.isEmpty) {
      reportError();
      return 'Error: pattern is required for search-text operation';
    }

    final project = _project;
    final String dirPath;
    try {
      dirPath = project.resolve(path);
    } on ProjectPathException catch (e) {
      e.report();
      return 'Error: ${e.message}';
    }
    if (!FileSystemEntity.isDirectorySync(dirPath)) {
      reportError();
      return 'Error: Directory not found: $path';
    }

    // Validate regex pattern
    try {
      RegExp(pattern, caseSensitive: caseSensitive);
    } catch (e) {
      reportError();
      return 'Error: Invalid regex pattern: $e';
    }

    // The real path of each file with a match, and the path to show for it:
    // null for a file that may not be read.
    final shownPaths = <String, String?>{};
    String? shownPathOf(String filePath) =>
        shownPaths.putIfAbsent(filePath, () {
          final shown = _joinShown(
              _shownPath(path), p.relative(filePath, from: dirPath));
          try {
            checkNoPrivateKey(project.checkEntry(filePath, shown), shown);
            return shown;
          } on ProjectPathException {
            return null;
          }
        });

    // Try using grep for maximum performance
    try {
      return await _searchWithGrep(
        dirPath: dirPath,
        shownPathOf: shownPathOf,
        pattern: pattern,
        filePattern: filePattern,
        caseSensitive: caseSensitive,
      );
    } catch (e) {
      // Fall back to Dart implementation
      return await _searchWithDart(
        dirPath: dirPath,
        shownPathOf: shownPathOf,
        pattern: pattern,
        filePattern: filePattern,
        caseSensitive: caseSensitive,
      );
    }
  }

  /// Search using grep command (fastest method)
  Future<String> _searchWithGrep({
    required String dirPath,
    required String? Function(String filePath) shownPathOf,
    required String pattern,
    String? filePattern,
    bool caseSensitive = true,
  }) async {
    final args = <String>[
      '-r', // Recursive; symbolic links in the folder are not followed
      '-n', // Show line numbers
      '-E', // Extended regex
      '--null', // A null character after the file name, which may hold a ":"
      '--include=${filePattern ?? '*'}', // File pattern filter
      if (!caseSensitive) '-i', // Case insensitive
      '-e', pattern, // Not an option, also when it starts with "-"
      '--',
      dirPath,
    ];

    final result = await Process.run('grep', args);

    if (result.exitCode != 0 && result.exitCode != 1) {
      // Exit code 1 means no matches found (not an error)
      throw Exception('grep failed: ${result.stderr}');
    }

    final matches = <Map<String, dynamic>>[];
    // Lines such as "Binary file ... matches" do not have this form.
    final form = RegExp(r'^([^\x00]+)\x00([0-9]+):(.*)$', dotAll: true);

    for (final line in (result.stdout as String).split('\n')) {
      final match = form.firstMatch(line);
      if (match == null) continue;

      final shown = shownPathOf(match[1]!);
      if (shown == null) continue;

      matches.add({
        'file': shown,
        'line': int.parse(match[2]!),
        'content': match[3]!.trim(),
      });
    }

    return jsonEncode(matches);
  }

  /// Fallback Dart implementation for systems without grep
  Future<String> _searchWithDart({
    required String dirPath,
    required String? Function(String filePath) shownPathOf,
    required String pattern,
    String? filePattern,
    bool caseSensitive = true,
  }) async {
    final regex = RegExp(pattern, caseSensitive: caseSensitive);
    final fileRegex = filePattern != null ? _globToRegex(filePattern) : null;

    final matches = <Map<String, dynamic>>[];

    await for (final entity
        in Directory(dirPath).list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;

      // Apply file pattern filter
      if (fileRegex != null && !fileRegex.hasMatch(p.basename(entity.path))) {
        continue;
      }

      final shown = shownPathOf(entity.path);
      if (shown == null) continue;

      // Skip binary files (simple heuristic)
      try {
        final content = await entity.readAsString();
        final lines = content.split('\n');

        for (var i = 0; i < lines.length; i++) {
          if (regex.hasMatch(lines[i])) {
            matches.add({
              'file': shown,
              'line': i + 1, // 1-indexed
              'content': lines[i].trim(),
            });
          }
        }
      } catch (e) {
        // Skip files that can't be read as text (binary files, etc.)
        continue;
      }
    }

    return jsonEncode(matches);
  }

  /// Convert glob pattern to regex
  RegExp _globToRegex(String glob) {
    final buffer = StringBuffer('^');
    for (var i = 0; i < glob.length; i++) {
      final c = glob[i];
      switch (c) {
        case '*':
          buffer.write('.*');
          break;
        case '?':
          buffer.write('.');
          break;
        case '.':
        case '(':
        case ')':
        case '[':
        case ']':
        case '{':
        case '}':
        case '^':
        case r'$':
        case '|':
        case r'\':
        case '+':
          buffer.write('\\$c');
          break;
        default:
          buffer.write(c);
      }
    }
    buffer.write(r'$');
    return RegExp(buffer.toString());
  }
}

/// The path that the results show for the input [path]: relative to the
/// project folder, empty for the project folder itself.
String _shownPath(String path) {
  final shown = p.normalize(path.trim());
  return shown == '.' ? '' : shown;
}

String _joinShown(String folder, String name) =>
    folder.isEmpty ? name : '$folder/$name';
