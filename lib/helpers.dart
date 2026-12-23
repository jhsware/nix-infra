import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:dotenv/dotenv.dart';
import 'package:path/path.dart' as path;

import 'package:ansi_escapes/ansi_escapes.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/nix_comments.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:dartssh2/dartssh2.dart';

void stderrLog(String message) {
  stderr.writeln(message);
}


void echo(String message) {
  final tmp = message.split('\n');
  final outp = tmp.map((str) => '- $str');
  print(outp.join('\n'));
}

void echoFromNode(String nodeName, String message) {
  final tmp = message.split('\n');
  final outp = tmp.map((str) => '$nodeName: $str');
  print(outp.join('\n'));
}

void echoDebug(String message) {
  print('DEBUG: $message');
}

void mkdir(String parentPath, {dynamic names}) {
  if (names == null) {
    Directory(parentPath).createSync(recursive: true);
  } else if (names is String) {
    Directory('$parentPath/$names').createSync(recursive: true);
  } else if (names is List<String>) {
    for (final name in names) {
      Directory('$parentPath/$name').createSync(recursive: true);
    }
  } else {
    throw Exception('Invalid type for names: ${names.runtimeType}');
  }
}

void touch(String parentPath, names) {
  if (names is String) {
    File('$parentPath/$names').createSync(recursive: true);
  } else if (names is List<String>) {
    for (final name in names) {
      File('$parentPath/$name').createSync(recursive: true);
    }
  } else {
    throw Exception('Invalid type for names: ${names.runtimeType}');
  }
}

final writeCreateMode = SftpFileOpenMode.write |
    SftpFileOpenMode.create |
    SftpFileOpenMode.truncate;

final _placeholder = RegExp(r'\[%%(.*?)%%\]');

/// Replaces the `[%%<key>%%]` placeholders in [contents].
///
/// `[%%secrets/<name>%%]` and `[%%secrets.netrc/<name>%%]` become `<name>`,
/// and the name is added to [expectedSecrets] (and, for netrc secrets, to
/// [expectedNetrcSecrets]). Other keys are replaced with their value in
/// [substitutions] or [nixExpressions]; unknown keys are left as they are.
///
/// With [isNix], [contents] is Nix source:
///
/// - The placeholders in its comments are left as they are: they are not
///   replaced and not added to the lists. A comment that shows the syntax,
///   such as `# [%%secrets/<name>%%]`, is then not taken for a secret.
/// - A value of [substitutions] is escaped for the place where the
///   placeholder stands: in a `"..."` or a `''...''` string, Nix reads
///   exactly the value. In code only a plain value is accepted (letters,
///   digits and `._/+:=@-`, no `..` in a path).
/// - A value of [nixExpressions] is Nix code that the caller built (see
///   `nixStringLiteral` in lib/escape.dart). It is inserted as it is, and
///   only in code.
///
/// Throws an [UnsafeValueException] that names the placeholder and [source],
/// the file that [contents] comes from, for a value that cannot be used: also
/// for each value with a control character.
///
/// Without [isNix] every value is inserted unchanged. Text for a shell, such
/// as the variables of an action, is escaped where the command is built.
String substitute(String contents, Map<String, String> substitutions,
    {List<String>? expectedSecrets,
    List<String>? expectedNetrcSecrets,
    Map<String, String> nixExpressions = const {},
    bool isNix = false,
    String? source}) {
  // A key can hold any character of a node name, also a quote. It is not in
  // the result, so it must not count when the strings are looked for.
  final tokens = isNix
      ? nixTokens(contents.replaceAllMapped(
          _placeholder,
          (match) => substitutions.containsKey(match[1]) ||
                  nixExpressions.containsKey(match[1])
              ? '[${'x' * (match[0]!.length - 2)}]'
              : match[0]!))
      : const <NixToken>[];

  return contents.replaceAllMapped(_placeholder, (match) {
    final placeholder = match[0]!;
    final key = match[1]!;
    final tokenIndex = isNix ? nixTokenIndexAt(tokens, match.start) : -1;
    final context = isNix ? tokens[tokenIndex].context : null;
    if (context == NixContext.comment) return placeholder;

    // Netrc secrets are deployed as encrypted files AND pre-decrypted into
    // combined-netrc before nixos-rebuild to solve the bootstrap problem.
    if (key.startsWith('secrets.netrc/')) {
      final secretName = key.split('/').last;
      expectedSecrets?.add(secretName);
      expectedNetrcSecrets?.add(secretName);
      return secretName;
    }
    // Secrets are deployed as encrypted files in /root/secrets of target node
    // so they won't exist in substitions.
    if (key.startsWith('secrets/')) {
      final secretName = key.split('/').last;
      expectedSecrets?.add(secretName);
      return secretName;
    }

    final what = source == null ? placeholder : '$placeholder in $source';
    final expression = nixExpressions[key];
    if (expression != null) {
      if (isNix && context != NixContext.code) {
        throw UnsafeValueException(
            what, 'it is a Nix expression, which cannot stand in a string');
      }
      return expression;
    }
    final value = substitutions[key];
    if (value == null) return placeholder;
    if (!isNix) return value;

    checkNoControlChars(value, what);
    if (context == NixContext.code) return _checkNixCodeValue(value, what);

    // The template text around the placeholder can form an escape or an
    // interpolation together with the value.
    final token = tokens[tokenIndex];
    final previous = tokenIndex == 0 ? null : tokens[tokenIndex - 1];
    return _escapeInNixString(
      value,
      what,
      indented: context == NixContext.indentedString,
      isEscaped: token.start < match.start,
      before: previous != null && previous.context == context
          ? contents.substring(previous.start, previous.end)
          : '',
      after: contents.substring(match.end),
    );
  });
}

final _plainNixCode = RegExp(r'^[A-Za-z0-9._/+:=@-]+$');

/// Returns [value] when it can stand in Nix code without changing the
/// expression around it, such as a node name in `./nodes/[%%nodeName%%].nix`.
String _checkNixCodeValue(String value, String what) {
  if (!_plainNixCode.hasMatch(value) || value.split('/').contains('..')) {
    throw UnsafeValueException(
        what,
        'outside a string only letters, digits and ._/+:=@- are allowed, '
        'and no ".." in a path',
        value: value);
  }
  return value;
}

/// [value] escaped for a place in a Nix string, a `''...''` string when
/// [indented] and else a `"..."` string.
///
/// [before] is the token of the string right before the value, or empty at
/// the start of the string, and [after] is the text that follows. With
/// [isEscaped] a backslash of the template escapes the first character of
/// the value.
String _escapeInNixString(String value, String what,
    {required bool indented,
    required bool isEscaped,
    required String before,
    required String after}) {
  if (indented &&
      before == "'" &&
      (value.isEmpty || value.startsWith("'") || value.startsWith(r'$'))) {
    // The quote before the value would join the quotes of the escape (or,
    // without a value, the quote after it): '[%%x%%]' in a shell script.
    return '\${${nixStringLiteral(value, what: what)}}';
  }

  var escaped = indented
      ? value.replaceAllMapped(
          RegExp(r"['$]"), (m) => m[0] == "'" ? r"''\'" : r"''$")
      : escapeNixString(value, what: what);
  if (isEscaped && (value.isEmpty || escaped != value)) {
    throw UnsafeValueException(
        what, 'it cannot stand after the backslash in the template',
        value: value);
  }
  if (before == r'$') {
    // `$` in the template and `{` in the value would be an interpolation.
    if (value.startsWith('{')) {
      escaped = indented ? "''\\$escaped" : '\\$escaped';
    } else if (value.isEmpty && after.startsWith(RegExp(r'[{$]|\[%%'))) {
      throw UnsafeValueException(
          what, 'it cannot be empty after the "\$" in the template',
          value: value);
    }
  }
  return escaped;
}

Stream<Uint8List> convertToUint8List(Stream<List<int>> input) {
  return input.map((List<int> data) => Uint8List.fromList(data));
}

/// Sends the local file [localPath] to [remotePath].
///
/// With [substitutions] or [nixExpressions], the placeholders are replaced
/// first (see [substitute]). In a `.nix` file the values are escaped and the
/// placeholders in comments are left as they are. A value that cannot be
/// used throws an error that names [localPath], and the remote file is not
/// changed.
Future<void> sftpSend(SftpClient sftp, String localPath, String remotePath,
    {Map<String, String>? substitutions,
    Map<String, String>? nixExpressions,
    List<String>? expectedSecrets,
    List<String>? expectedNetrcSecrets}) async {
  final local = File(localPath);
  if (substitutions == null && nixExpressions == null) {
    final remote = await sftp.open(remotePath, mode: writeCreateMode);
    final readStream = local.openRead();
    await remote.write(convertToUint8List(readStream));
  } else {
    // Do variable substitution [%%sshKeyPubPath%%] => { sshKeyPubPath }
    // Before the remote file is opened, because that empties it.
    final contents = substitute(
        await local.readAsString(), substitutions ?? const {},
        expectedSecrets: expectedSecrets,
        expectedNetrcSecrets: expectedNetrcSecrets,
        nixExpressions: nixExpressions ?? const {},
        isNix: localPath.endsWith('.nix') || remotePath.endsWith('.nix'),
        source: localPath);
    await sftpWrite(sftp, contents, remotePath);
  }
}

Future<void> sftpMkDir(SftpClient sftp, String remotePath) async {
  try {
    await sftp.stat(remotePath);
  } on SftpStatusError catch (e) {
    if (e.code == 2) {
      // 2 = file not found
      await sftp.mkdir(remotePath);
    }
  }
}

/// Creates nested directories on the remote server recursively.
/// Unlike [sftpMkDir] which only creates a single directory level,
/// this function creates all intermediate directories as needed.
Future<void> sftpMkDirRecursive(SftpClient sftp, String remotePath) async {
  final parts = remotePath.split('/').where((p) => p.isNotEmpty).toList();
  String currentPath = '';
  for (final part in parts) {
    currentPath = '$currentPath/$part';
    await sftpMkDir(sftp, currentPath);
  }
}


Future<void> sftpWrite(
  SftpClient sftp,
  String contents,
  String remotePath,
) async {
  final remote = await sftp.open(remotePath, mode: writeCreateMode);
  await remote.writeBytes(Uint8List.fromList(utf8.encode(contents)));
}

/// Reads the text file [remotePath]. Null when it does not exist.
Future<String?> sftpReadString(SftpClient sftp, String remotePath) async {
  final SftpFile remote;
  try {
    remote = await sftp.open(remotePath);
  } on SftpStatusError catch (e) {
    if (e.code == 2) return null; // 2 = file not found
    rethrow;
  }
  try {
    return utf8.decode(await remote.readBytes(), allowMalformed: true);
  } finally {
    await remote.close();
  }
}

Future<bool> sftpExists(
  SftpClient sftp,
  String remotePath,
) async {
  try {
    final remote = await sftp.stat(remotePath);
    return remote.isFile || remote.isDirectory || false;
  } catch (err) {
    return false;
  }
}

/// Get SSH key as PEM string from a ClusterNode.
///
/// Reads [ClusterNode.getEffectiveSshKeyPath]: the node's `ssh_key` of
/// servers.yaml, else `<workingDir>/ssh/<sshKeyName>`. Only for a node with
/// a key file; a login uses `identitiesOf` of lib/ssh_identity.dart, which
/// follows the key source of the node.
Future<String> getSshKeyAsPemFromNode(
    Directory workingDir, ClusterNode node) async {
  final keyPath = node.getEffectiveSshKeyPath(workingDir.path);
  final sshKey = await File(keyPath).readAsString();
  return sshKey.trim();
}

String fileName(File file) {
  return file.path.split('/').last;
}

String trimQuotes(String inp) {
  if (inp.startsWith('"')) {
    inp = inp.substring(1, inp.length - 1);
  }
  if (inp.endsWith('"')) {
    inp = inp.substring(0, inp.length - 1);
  }
  return inp;
}

void printBar(int val) {
  if (val < 25) {
    stdout.write('.⎽');
  } else if (val < 60) {
    stdout.write('.⎼');
  } else if (val < 90) {
    stdout.write('.⎻');
  } else {
    stdout.write('.⎺');
  }
}

Future<List<ClusterNode>> getServersWithoutNixos(
    Directory workingDir, Iterable<ClusterNode> nodes,
    {bool debug = false}) async {
  List<ClusterNode> nodesWithUbuntu = [];
  await Future.wait(nodes.map((node) async {
    final res = await runCommandOverSsh(workingDir, node, 'uname -v');
    if (res.contains('Ubuntu')) {
      nodesWithUbuntu.add(node);
      if (debug) echoDebug('- ${node.name}: Ubuntu');
    } else {
      if (debug) echoDebug('+ ${node.name}: NixOS');
    }
  }));

  return nodesWithUbuntu;
}

class AsciiProgressBar {
  final progressBars = <List<String>>[];
  AsciiProgressBar();

  int update(int? index, String chars) {
    stdout.write(ansiEscapes.cursorUp(progressBars.length));
    //stdout.write(ansiEscapes.eraseLines(progressBars.length));
    if (index == null) {
      index = progressBars.length;
      progressBars.add([chars]);
    } else {
      progressBars[index].add(chars);
    }
    for (var i = -1; ++i < progressBars.length;) {
      stdout.write(progressBars[i].join(''));
      stdout.write(ansiEscapes.cursorNextLine);
    }
    return index;
  }
}

Future<Map<String, String>> getOverlayMeshIps(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
) async {
  final etcdNode = cluster.firstWhere((node) => node.name == 'etcd001');
  final SSHSocket connection = await waitAndGetSshConnection(etcdNode);
  final SSHClient sshClient =
      await getSshClient(workingDir, etcdNode, connection);
  final res = await sshClient.run('''
      export ETCDCTL_DIAL_TIMEOUT=3s
      export ETCDCTL_CACERT=/root/certs/ca-chain.cert.pem
      export ETCDCTL_CERT=/root/certs/${etcdNode.name}-client-tls.cert.pem
      export ETCDCTL_KEY=/root/certs/${etcdNode.name}-client-tls.key.pem
      export ETCDCTL_API=3
      etcdctl --endpoints=https://${etcdNode.ipAddr}:2379 get --prefix /coreos.com/network/subnets
    ''', stdout: true, stderr: true);
  await closeSshQuietly(sshClient);
  final resStr = utf8.decode(res);

  Map<String, String> overlayIps = {};
  String subnet = '';
  for (final line in resStr.split('\n')) {
    if (line.isEmpty) {
      continue;
    }

    if (line.startsWith('/')) {
      subnet = line.split('/').last;
      continue;
    }

    if (line.startsWith('{')) {
      final json = jsonDecode(line);
      final nodeName = cluster.firstWhere((node) {
        return node.ipAddr == json['PublicIP'];
      }).name;
      // overlayIps[nodeName] = {
      //   'subnet': subnet,
      //   'overlayIp': subnet.split('-').first,
      // };
      overlayIps[nodeName] = subnet.split('-').first;
    }
  }

  echo(overlayIps.toString());
  return overlayIps;
}

String multi(Iterable<String> lines) {
  return lines.toList().join('\n');
}

/// The configuration of one nix-infra invocation: the variables of
/// [envFile] (when it exists) overlaid with the process environment.
///
/// - A non-empty process variable wins over the same name in the file.
/// - An empty process variable never shadows a file value; it is only
///   kept when the file does not define the name.
/// - `$VAR` interpolation inside the file is done by the dotenv parser and
///   is unchanged.
///
/// [processEnvironment] defaults to [Platform.environment]; tests pass a map.
DotEnv envWithProcessPrecedence(File? envFile,
    {Map<String, String>? processEnvironment}) {
  final process = processEnvironment ?? Platform.environment;
  final env = DotEnv(); // without the platform environment; added below
  // Check first: dotenv prints "[dotenv] Load failed" for a missing file.
  if (envFile != null && envFile.existsSync()) env.load([envFile.path]);
  env.addAll({
    for (final e in process.entries)
      if (e.value.isNotEmpty || env[e.key] == null) e.key: e.value,
  });
  return env;
}

/// Loads the configuration from an env file and the process environment.
///
/// The env file is:
/// - `<workingDir>/.env` when [envFileName] is null. It is optional: when it
///   does not exist, the result is the process environment only.
/// - [envFileName] when it is an absolute path.
/// - [envFileName] resolved against [workingDir] (not the current folder)
///   when it is a relative path.
///
/// A file that was named must exist: throws an [Exception] with the resolved
/// path when it does not. Pass null, not `'.env'`, for the optional default.
///
/// A non-empty variable in the process environment wins over the same name
/// in the file; an empty one does not hide a file value. See
/// [envWithProcessPrecedence]. [processEnvironment] defaults to
/// [Platform.environment] and exists for tests and library callers.
Future<DotEnv> loadEnv(String? envFileName, Directory workingDir,
    {Map<String, String>? processEnvironment}) async {
  // path.join drops workingDir when envFileName is absolute.
  final envFile = File(
      path.normalize(path.join(workingDir.path, envFileName ?? '.env')));
  if (envFileName != null && !envFile.existsSync()) {
    throw Exception('The --env file does not exist: ${envFile.path}');
  }
  return envWithProcessPrecedence(envFile,
      processEnvironment: processEnvironment);
}

Future<Directory> getWorkingDirectory(String dirName) async {
  final workingDir = Directory(path.normalize(path.absolute(dirName)));
  if (!await workingDir.exists()) {
    throw Exception('Working directory does not exist: ${workingDir.path}');
  }
  return workingDir;
}
