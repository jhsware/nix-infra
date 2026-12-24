import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:dotenv/dotenv.dart';
import 'package:path/path.dart' as path;

import 'package:ansi_escapes/ansi_escapes.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/etcd_command.dart';
import 'package:nix_infra/nix_comments.dart';
import 'package:nix_infra/provision_plan.dart';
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

/// Those of [nodes] that do not run NixOS, by their `/etc/os-release`.
///
/// Throws when a node cannot be reached. [debug] prints the system of each.
Future<List<ClusterNode>> getServersWithoutNixos(
    Directory workingDir, Iterable<ClusterNode> nodes,
    {bool debug = false}) async {
  final withoutNixos = <ClusterNode>[];
  await Future.wait(nodes.map((node) async {
    final system = await readNodeSystem(workingDir, node);
    final isNixos = system.kind == SystemKind.nixos;
    if (!isNixos) withoutNixos.add(node);
    if (debug) {
      echoDebug('${isNixos ? '+' : '-'} ${node.name}: ${system.label}');
    }
  }));

  return withoutNixos;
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

const _overlaySubnetsPrefix = '/coreos.com/network/subnets';

/// The command on the control node [etcdNode] that prints the subnets that
/// Flannel gave to the nodes, for [parseOverlayIps].
String overlaySubnetsCommand(ClusterNode etcdNode) =>
    etcdctlCommand(etcdNode.name, [
      etcdEndpointOption(etcdNode),
      'get',
      '--prefix',
      _overlaySubnetsPrefix,
    ]);

/// The key of a subnet in etcd: `<prefix>/<address>-<prefix length>`.
final _overlaySubnetKey = RegExp('^${RegExp.escape(_overlaySubnetsPrefix)}'
    r'/([^/]+)-[0-9]{1,3}$');

/// The overlay address of each node of [cluster], by node name, from
/// [etcdOutput], what [overlaySubnetsCommand] printed: a line with the key
/// and a line with the value (JSON with a `PublicIP`) for each subnet.
///
/// Every node that runs Flannel can probably write there, so nothing in the
/// text is trusted. An entry whose address is not an IP address, whose value
/// has another form, or whose `PublicIP` belongs to no node of [cluster] is
/// skipped, and [warn] gets a message. Throws an [Exception] when a node has
/// two different overlay addresses, or two nodes have the same: then it is
/// not clear which entry is right.
Map<String, String> parseOverlayIps(
  String etcdOutput,
  Iterable<ClusterNode> cluster, {
  void Function(String message) warn = echo,
}) {
  final overlayIps = <String, String>{};
  final nodeNames = <InternetAddress, String>{};

  void skip(String line, String reason) => warn('WARNING! Skipped the entry '
      '${quoteForMessage(line)} of the overlay network in etcd: $reason');

  void addEntry(String key, String value) {
    final keyMatch = _overlaySubnetKey.firstMatch(key);
    if (keyMatch == null) {
      return skip(key,
          'the key is not $_overlaySubnetsPrefix/<address>-<prefix length>');
    }
    final InternetAddress overlayIp;
    try {
      overlayIp =
          InternetAddress(checkIpAddress(keyMatch[1]!, 'overlay address'));
    } on UnsafeValueException catch (e) {
      return skip(key, 'the address in the key: ${e.reason}');
    }

    Object? json;
    try {
      json = jsonDecode(value);
    } on FormatException {
      // Reported below.
    }
    if (json case {'PublicIP': final String publicIp}) {
      final address = InternetAddress.tryParse(publicIp);
      final node = address == null
          ? null
          : cluster
              .where((node) => InternetAddress.tryParse(node.ipAddr) == address)
              .firstOrNull;
      if (node == null) {
        return skip(key,
            'no node has its PublicIP ${quoteForMessage(publicIp)}');
      }

      final known = overlayIps[node.name];
      if (known != null && InternetAddress(known) != overlayIp) {
        throw Exception('The node ${quoteForMessage(node.name)} has two '
            'overlay addresses in etcd: $known and ${overlayIp.address}. '
            'Delete the entry below $_overlaySubnetsPrefix that is wrong.');
      }
      final owner = nodeNames[overlayIp];
      if (owner != null && owner != node.name) {
        throw Exception('The nodes ${quoteForMessage(owner)} and '
            '${quoteForMessage(node.name)} have the same overlay address in '
            'etcd: ${overlayIp.address}. Delete the entry below '
            '$_overlaySubnetsPrefix that is wrong.');
      }
      overlayIps[node.name] = overlayIp.address;
      nodeNames[overlayIp] = node.name;
    } else {
      skip(key, 'its value is not JSON with a PublicIP');
    }
  }

  String? key;
  for (final line in const LineSplitter().convert(etcdOutput)) {
    if (line.isEmpty) continue;
    if (line.startsWith('/')) {
      if (key != null) skip(key, 'it has no value');
      key = line;
    } else if (key == null) {
      skip(line, 'it has no key');
    } else {
      addEntry(key, line);
      key = null;
    }
  }
  if (key != null) skip(key, 'it has no value');
  return overlayIps;
}

/// The overlay address of each node of [cluster], by node name, read from
/// etcd on the control node `etcd001`. See [parseOverlayIps].
Future<Map<String, String>> getOverlayMeshIps(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
) async {
  final etcdNode = cluster.where((node) => node.name == 'etcd001').firstOrNull;
  if (etcdNode == null) {
    throw Exception('The cluster has no node "etcd001". The overlay '
        'addresses of the nodes are read from etcd on that node.');
  }
  final command = overlaySubnetsCommand(etcdNode);
  final SSHSocket connection = await waitAndGetSshConnection(etcdNode);
  final SSHClient sshClient =
      await getSshClient(workingDir, etcdNode, connection);
  final SSHRunResult result;
  try {
    result = await sshClient.runWithResult(command);
  } finally {
    await closeSshQuietly(sshClient);
  }
  if (result.exitCode != 0) {
    // etcdctl writes its log first, and the error on the last line.
    final errors = utf8.decode(result.stderr, allowMalformed: true).trim();
    echo('WARNING! Reading the overlay addresses from etcd failed on '
        '${etcdNode.name}: ${quoteForMessage(errors.split('\n').last)}');
  }

  final overlayIps = parseOverlayIps(
      utf8.decode(result.stdout, allowMalformed: true), cluster);
  echo(overlayIps.toString());
  return overlayIps;
}

/// [bytes] random bytes as hexadecimal characters.
String randomHex(int bytes) => List.generate(
        bytes, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'))
    .join();

final _random = Random.secure();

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
  final envFile = File(envFilePath(envFileName, workingDir));
  if (envFileName != null && !envFile.existsSync()) {
    throw Exception('The --env file does not exist: ${envFile.path}');
  }
  return envWithProcessPrecedence(envFile,
      processEnvironment: processEnvironment);
}

/// The path of the env file that [loadEnv] reads. The file may be missing.
String envFilePath(String? envFileName, Directory workingDir) =>
    // path.join drops workingDir when envFileName is absolute.
    path.normalize(path.join(workingDir.path, envFileName ?? '.env'));

Future<Directory> getWorkingDirectory(String dirName) async {
  final workingDir = Directory(path.normalize(path.absolute(dirName)));
  if (!await workingDir.exists()) {
    throw Exception('Working directory does not exist: ${workingDir.path}');
  }
  return workingDir;
}
