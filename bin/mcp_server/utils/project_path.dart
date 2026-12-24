import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'call_log.dart';

// The rule for a local path that the caller of an MCP tool gives: a path
// inside the project folder (`--project-dir`, the `workingDir` of the tool),
// never a path elsewhere on the machine of the MCP server
// (docs/design/ssh_agent_keys.md §9), and never a file that holds keys or
// passwords. Used by `file-upload` ([resolveProjectPath]), and by
// `configuration-files` and the edit tool, which reach only some folders of
// the project ([AllowedProjectPaths]).
//
// A path is accepted when, in this order:
// 1. it is not empty and has no control character;
// 2. it is relative (a `~` is not expanded);
// 3. no segment starts with `.` (no `..`, `.env`, `.git`, `.ssh`);
// 4. its first segment is not one of [protectedProjectFolders], in any
//    letter case (macOS ignores the case by default);
// 5. it exists;
// 6. its real path (symbolic links resolved) is the real path of the
//    project folder or inside it, compared by path segments and not as a
//    string prefix (`/p/proj2` is not inside `/p/proj`), and, relative to
//    the project folder, has no hidden segment and does not start with one
//    of [protectedProjectFolders]. So a symbolic link inside the project
//    that leads out of it, or to `.env` or `ca/`, is refused too;
// 7. when it is a file: neither its name nor the name of the real file is
//    one of a server list, an env file or a key file (`_refusedFileName`),
//    and it is not one of the `refusedFiles` of the caller (the file of
//    `--env` and the key map).
//
// The content is a check of its own, [checkNoPrivateKey], because it reads
// the whole file.
//
// The texts of the errors name only the path that the caller gave (or a
// path below it, inside the project folder), never a resolved path.

/// The folders of the project that hold the private key files of the
/// classic way (`ssh/<SSH_KEY>`), the encrypted secrets (`secrets/`), and
/// the TLS keys of the nodes, which are not encrypted (`ca/`). They are
/// inside the project folder and still refused.
const protectedProjectFolders = {'ssh', 'secrets', 'ca'};

/// The names, in lower case, of files that hold addresses, passwords or
/// keys, in every folder of the project.
final _refusedFileName = RegExp(
    r'^(servers\.ya?ml|env|.*\.(env|key|pem|p12|pfx)|id_(rsa|ed25519|ecdsa).*)$');

/// The first line of a private key: PEM (PKCS #1, PKCS #8, SEC 1), OpenSSH
/// or PGP. At most [_maxHeaderLength] characters.
final _privateKeyHeader =
    RegExp(r'-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY( BLOCK)?-----');
const _maxHeaderLength = 100;

final _controlChar = RegExp(r'[\x00-\x1F\x7F]');

/// A local path that cannot be used. [message] is the short reason.
class ProjectPathException implements Exception {
  const ProjectPathException(this.message, {this.isRefusal = true});

  final String message;

  /// Whether the rule refuses the path; false when there is nothing to read
  /// at it.
  final bool isRefusal;

  /// Notes for the call log how this ends the tool call.
  void report() => isRefusal ? reportRefusal() : reportError();

  @override
  String toString() => message;
}

/// The real path of [projectDir]: absolute, with its symbolic links
/// resolved (the project folder itself may be below a link, such as `/tmp`
/// or `/var` on macOS).
String projectRealPath(Directory projectDir) {
  try {
    return projectDir.absolute.resolveSymbolicLinksSync();
  } on FileSystemException {
    throw const ProjectPathException('The project folder cannot be read',
        isRefusal: false);
  }
}

/// The real path of [input], a path relative to [projectDir], when the rule
/// accepts it. Throws a [ProjectPathException] with the reason otherwise.
String resolveProjectPath(Directory projectDir, String input,
    {Iterable<String> refusedFiles = const []}) {
  final path = _checkInput(input);
  _checkNotProtected(p.split(path), path);
  return checkProjectEntry(projectRealPath(projectDir),
      p.join(projectDir.absolute.path, p.normalize(path)), path,
      refusedFiles: refusedFiles);
}

/// The real path of [path] when it is an entry of the project whose real
/// path is [root] that the rule accepts (step 5 to 7 of the rule). [path]
/// is absolute and may be, or pass through, a symbolic link. [shown] is the
/// path that the errors name: the path that the caller gave, or a path
/// below it.
///
/// [refusedFiles] are absolute paths of files that are refused under any
/// name; one that does not exist is skipped.
///
/// With [mayBeMissing] a path that does not exist is accepted when its
/// nearest folder that exists is; the result is that folder with the rest
/// of [path]. A broken symbolic link is still refused.
///
/// Throws a [ProjectPathException] with the reason otherwise.
String checkProjectEntry(String root, String path, String shown,
    {Iterable<String> refusedFiles = const [], bool mayBeMissing = false}) {
  final real = _realPath(path, mayBeMissing: mayBeMissing);
  if (real == null) {
    // Missing, a broken symbolic link, or a loop of links.
    throw ProjectPathException('Local path not found: $shown',
        isRefusal: false);
  }
  if (real == root) return real;
  if (!p.isWithin(root, real)) {
    throw ProjectPathException('Path is outside the project folder: $shown');
  }
  final segments = p.split(p.relative(real, from: root));
  _checkNotHidden(segments, shown);
  _checkNotProtected(segments, shown);
  if (!FileSystemEntity.isDirectorySync(real)) {
    if ([path, real].any((f) =>
            _refusedFileName.hasMatch(p.basename(f).toLowerCase())) ||
        refusedFiles.any((f) => _isSameFile(f, real))) {
      throw ProjectPathException(
          'No server list, env file or key file allowed: $shown');
    }
  }
  return real;
}

/// Throws a [ProjectPathException] when the file [real] holds the header of
/// a private key, wherever it is: a bundle may start with the certificates.
/// [shown] is the path that the error names.
void checkNoPrivateKey(String real, String shown) {
  final bool holdsKey;
  try {
    holdsKey = _holdsPrivateKey(real);
  } on FileSystemException {
    // The text of the exception holds the real path: not passed on.
    throw ProjectPathException('Cannot read file: $shown', isRefusal: false);
  }
  if (holdsKey) {
    throw ProjectPathException(
        'No file with a private key in it allowed: $shown');
  }
}

/// The folders and files of a project that a tool may reach, with the rule
/// of this file for every path.
class AllowedProjectPaths {
  const AllowedProjectPaths(this.projectDir, this.allowed,
      {this.refusedFiles = const []});

  final Directory projectDir;

  /// Absolute paths of folders and files of the project. One that does not
  /// exist allows nothing that exists.
  final List<String> allowed;

  /// See [checkProjectEntry].
  final List<String> refusedFiles;

  /// The real path of [input], a path relative to [projectDir] (`.` is the
  /// project folder), when it is allowed.
  ///
  /// [input] itself must be below an allowed path, and so must its real
  /// path. A path that does not exist is accepted: the caller looks what is
  /// there, and may make it.
  ///
  /// Throws a [ProjectPathException] with the reason otherwise.
  String resolve(String input) {
    final path = input.trim() == '.' ? '.' : _checkInput(input);
    final absolute = p.normalize(p.join(projectDir.absolute.path, path));
    // Before the file system is asked, so that the answer does not tell
    // what exists elsewhere in the project.
    if (!allowed.any((a) => _isOrIsWithin(p.normalize(a), absolute))) {
      throw ProjectPathException('Not allowed for: $path');
    }
    _checkNotProtected(p.split(path), path);
    return checkEntry(absolute, path, mayBeMissing: true);
  }

  /// The real path of [path], an absolute path of an entry below a path
  /// that [resolve] gave, when it is allowed. [shown] is the path that the
  /// errors name.
  String checkEntry(String path, String shown, {bool mayBeMissing = false}) {
    final real = checkProjectEntry(projectRealPath(projectDir), path, shown,
        refusedFiles: refusedFiles, mayBeMissing: mayBeMissing);
    final isAllowed = allowed.any((a) {
      final realAllowed = _realPath(a, mayBeMissing: true);
      return realAllowed != null && _isOrIsWithin(realAllowed, real);
    });
    if (!isAllowed) throw ProjectPathException('Not allowed for: $shown');
    return real;
  }
}

bool _isOrIsWithin(String folder, String path) =>
    folder == path || p.isWithin(folder, path);

/// [input] without blanks around it (step 1 to 3 of the rule).
String _checkInput(String input) {
  final path = input.trim();
  if (path.isEmpty) {
    throw const ProjectPathException('Empty local path', isRefusal: false);
  }
  if (_controlChar.hasMatch(path)) {
    throw const ProjectPathException(
        'No control characters allowed in a local path');
  }
  if (p.isAbsolute(path)) {
    throw ProjectPathException('No absolute paths allowed: $path');
  }
  _checkNotHidden(p.split(path), path);
  return path;
}

void _checkNotHidden(List<String> segments, String shown) {
  if (segments.any((s) => s.startsWith('.'))) {
    throw ProjectPathException(
        'No hidden files or directories allowed: $shown');
  }
}

void _checkNotProtected(List<String> segments, String shown) {
  if (protectedProjectFolders.contains(segments.first.toLowerCase())) {
    throw ProjectPathException(
        'No files from ssh/, secrets/ or ca/ allowed: $shown');
  }
}

/// The real path of [path], or null when it does not exist. With
/// [mayBeMissing] the missing part is added to the real path of the nearest
/// folder that exists; null is then a broken link or a loop of links.
String? _realPath(String path, {required bool mayBeMissing}) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    if (!mayBeMissing ||
        FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
      return null;
    }
    final parent = p.dirname(path);
    if (parent == path) return null;
    final realParent = _realPath(parent, mayBeMissing: true);
    return realParent == null ? null : p.join(realParent, p.basename(path));
  }
}

/// Whether [file], with its symbolic links resolved, is the file [real],
/// also under another name (a hard link).
bool _isSameFile(String file, String real) {
  final realFile = _realPath(file, mayBeMissing: false);
  if (realFile == null) return false;
  try {
    return FileSystemEntity.identicalSync(realFile, real);
  } on FileSystemException {
    return false; // [real] does not exist.
  }
}

bool _holdsPrivateKey(String path) {
  final file = File(path).openSync();
  try {
    var text = '';
    while (true) {
      final bytes = file.readSync(64 * 1024);
      if (bytes.isEmpty) return false;
      // The end of the part before: the header may lie across two parts.
      text = text.substring(max(0, text.length - _maxHeaderLength)) +
          latin1.decode(bytes);
      if (_privateKeyHeader.hasMatch(text)) return true;
    }
  } finally {
    file.closeSync();
  }
}
