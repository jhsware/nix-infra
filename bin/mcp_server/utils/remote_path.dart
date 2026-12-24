import 'dart:io';

import 'package:dartssh2/dartssh2.dart' show SftpClient;
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:path/path.dart' as p;

// Where the MCP tool `file-upload` may write on a node: the upload root and
// what is below it. The path is checked twice: as text before a node is
// looked up ([resolveRemotePath]), and on the node with its symbolic links
// resolved, before anything is made or written there ([openRemoteFolder],
// [checkRemoteEntry]).

/// The upload root when the server is started without `--upload-root`.
const defaultUploadRoot = '/root/uploads';

const _uploadRootFlag = '--upload-root=';

/// A remote path that is refused. [message] is the reason.
class RemotePathException implements Exception {
  const RemotePathException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The upload root that the start arguments of an MCP server give,
/// normalized. Throws a [FormatException] when it cannot be used.
String uploadRootOf(List<String> arguments) {
  var root = defaultUploadRoot;
  for (final arg in arguments) {
    if (!arg.startsWith(_uploadRootFlag)) continue;
    final value = arg.substring(_uploadRootFlag.length);
    final reason = _reasonAgainst(value);
    if (reason != null) {
      throw FormatException(
          '$_uploadRootFlag${quoteForMessage(value)}: $reason');
    }
    root = p.posix.normalize(value);
    if (root == '/') {
      throw FormatException('$_uploadRootFlag${quoteForMessage(value)}: '
          'the whole file system cannot be the upload root');
    }
  }
  return root;
}

/// [uploadRootOf], or `ERROR! <text>` on stderr and exit code 2.
String uploadRootOrExit(List<String> arguments) {
  try {
    return uploadRootOf(arguments);
  } on FormatException catch (e) {
    stderr.writeln('ERROR! ${e.message}');
    exit(2);
  }
}

/// The normalized path of the folder [input] on a node: [uploadRoot], or a
/// folder below it, compared by path segments. Null and an empty [input]
/// give [uploadRoot], which is normalized.
///
/// Throws a [RemotePathException] otherwise.
String resolveRemotePath(String uploadRoot, String? input) {
  if (input == null || input.isEmpty) return uploadRoot;
  final reason = _reasonAgainst(input);
  if (reason != null) {
    throw RemotePathException('remote_path ${quoteForMessage(input)}: $reason');
  }
  final path = p.posix.normalize(input);
  if (!_isOrIsWithin(uploadRoot, path)) {
    throw RemotePathException('remote_path ${quoteForMessage(input)}: files '
        'are uploaded only to $uploadRoot and the folders below it. The '
        'operator can name another folder with --upload-root when the MCP '
        'server is started');
  }
  return path;
}

/// Makes the folder [remotePath] (from [resolveRemotePath]) on the node, and
/// returns its real path and the real path of [uploadRoot].
///
/// [uploadRoot] itself may be a symbolic link: the operator chose it. Below
/// it, a link that leads out of it throws a [RemotePathException] before
/// anything is made behind the link.
Future<({String root, String folder})> openRemoteFolder(
    SftpClient sftp, String uploadRoot, String remotePath) async {
  await sftpMkDirRecursive(sftp, uploadRoot);
  final root = await sftp.absolute(uploadRoot);
  if (!p.posix.isAbsolute(root) || root == '/') {
    throw RemotePathException(
        'The upload root $uploadRoot cannot be used on this node');
  }

  var folder = root;
  if (remotePath != uploadRoot) {
    final below = p.posix.relative(remotePath, from: uploadRoot);
    for (final name in p.posix.split(below)) {
      folder = await checkRemoteEntry(sftp, root, '$folder/$name');
      await sftpMkDir(sftp, folder);
    }
  }
  return (root: root, folder: folder);
}

/// The real path of [path] on the node, an entry of a folder that exists;
/// the entry itself may be missing. Throws a [RemotePathException] when a
/// symbolic link leads out of [realRoot], the real path of the upload root.
Future<String> checkRemoteEntry(
    SftpClient sftp, String realRoot, String path) async {
  final real = await sftp.absolute(path);
  if (!isBelowRoot(realRoot, real)) {
    throw RemotePathException('A symbolic link on the node leads out of the '
        'upload root: $path');
  }
  return real;
}

/// Whether [real], as a node gave it, is a path below [realRoot].
bool isBelowRoot(String realRoot, String real) =>
    p.posix.isAbsolute(real) &&
    !p.posix.split(real).contains('..') &&
    p.posix.isWithin(realRoot, real);

bool _isOrIsWithin(String folder, String path) =>
    folder == path || p.posix.isWithin(folder, path);

/// Why [path] cannot be a folder on a node, or null.
String? _reasonAgainst(String path) {
  if (path.contains(RegExp(r'[\x00-\x1F\x7F]'))) {
    return 'it contains a control character';
  }
  if (!path.startsWith('/')) return 'it must be an absolute path';
  if (path.split('/').contains('..')) return 'it must not contain ".."';
  return null;
}
