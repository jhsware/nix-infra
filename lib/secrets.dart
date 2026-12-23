import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/secret_codec.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/types.dart';
import 'package:dartssh2/dartssh2.dart';

// Secrets are stored in [project]/secrets/<name> (see lib/secret_codec.dart
// for the file formats), encrypted with the files key (SECRETS_PASS).
//
// When deploying apps on a node, the secrets the node configuration refers
// to are decrypted locally and encrypted again on the node with
// `systemd-creds encrypt - /root/secrets/<name>`. Secrets in /root/secrets
// that are no longer needed are removed after the next successful
// nixos-rebuild (lib/secret_cleanup.dart).

/// Thrown by [readSecret] when `secrets/<name>` does not exist.
class SecretNotFound implements Exception {
  const SecretNotFound(this.name);

  final String name;

  @override
  String toString() => 'SecretNotFound: Secret "$name" not found';
}

/// Thrown by [saveSecret] when `secrets/<name>` exists and `overwrite` is
/// false.
class SecretExists implements Exception {
  const SecretExists(this.name);

  final String name;

  @override
  String toString() => 'SecretExists: Secret "$name" exists';
}

/// Thrown when a secret name is empty, contains "/" or starts with "."
/// (see [isValidSecretName]). [source] is the file whose
/// `[%%secrets/<name>%%]` placeholder gave the name, when there is one.
///
/// It is an [Exception], not an [ArgumentError], so the CLI reports it as
/// an error (`ERROR: ...`, exit code 1) and not as a usage error.
class InvalidSecretName implements Exception {
  const InvalidSecretName(this.name, {this.source});

  final String name;
  final String? source;

  @override
  String toString() =>
      'Invalid secret name "$name"${source == null ? '' : ' in $source'}: '
      'a secret name must not be empty, contain "/" or start with "."';
}

/// Where secret warnings are written. Tests can replace it to capture the
/// output.
void Function(String message) secretWarningSink = stderrLog;

bool _legacyWarningShown = false;

/// Lets the next read of a legacy file print the warning again (for tests).
void resetLegacySecretWarning() {
  _legacyWarningShown = false;
}

Directory _secretsDir(Directory workingDir) =>
    Directory('${workingDir.path}/secrets');

/// True when [name] can be the name of a secret: not empty, no "/" (it
/// would leave the secrets folder) and no leading "." (dot files are
/// reserved, such as the temporary files of [saveSecret]).
bool isValidSecretName(String name) =>
    name.isNotEmpty && !name.contains('/') && !name.startsWith('.');

/// Throws [InvalidSecretName] when [name] is not a valid secret name.
void _checkSecretName(String name) {
  if (!isValidSecretName(name)) throw InvalidSecretName(name);
}

/// True when `secrets/<name>` exists.
bool secretExists(Directory workingDir, String name) {
  _checkSecretName(name);
  return File('${_secretsDir(workingDir).path}/$name').existsSync();
}

/// The `kind` stored in a v2 file: [kSecretKindGithubNetrc] when [value] is
/// one netrc entry
/// `machine api.github.com login x-access-token password <token>`,
/// else [kSecretKindText].
String detectSecretKind(String value) {
  final tokens =
      value.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
  if (tokens.length != 6 || tokens.first != 'machine') return kSecretKindText;
  final fields = <String, String>{};
  for (var i = 0; i < tokens.length; i += 2) {
    final key = tokens[i];
    if (!const {'machine', 'login', 'password'}.contains(key) ||
        fields.containsKey(key)) {
      return kSecretKindText;
    }
    fields[key] = tokens[i + 1];
  }
  return fields['machine'] == 'api.github.com' &&
          fields['login'] == 'x-access-token'
      ? kSecretKindGithubNetrc
      : kSecretKindText;
}

Future<void> _chmod(String mode, String path) async {
  // Only the mode and the path are passed to the child process, never a
  // secret value.
  final res = await Process.run('chmod', [mode, path]);
  if (res.exitCode != 0) {
    throw FileSystemException('chmod $mode failed: ${res.stderr}', path);
  }
}

/// Encrypts [secret] with [secretsPassword] (the files key or a password)
/// and writes it as a `nix-infra-secret/v2` file to `secrets/<name>`.
///
/// The write is atomic: the file is written to `secrets/.tmp-<random>`
/// (mode 600), read back and decrypted to check it, then renamed onto
/// `secrets/<name>` and set to mode 400. The value is never written to disk
/// in plaintext and never passed to a child process.
///
/// Throws [SecretExists] when the secret exists and [overwrite] is false.
Future<void> saveSecret(Directory workingDir, String secretsPassword,
    String secretNamespace, String secret,
    {bool overwrite = false, bool debug = false}) async {
  _checkSecretName(secretNamespace);
  final secretsDir = _secretsDir(workingDir);

  if (!secretsDir.existsSync()) {
    echo('Create secrets dir');
    await secretsDir.create(recursive: true);
    await _chmod('700', secretsDir.path);
  }

  final target = File('${secretsDir.path}/$secretNamespace');
  if (!overwrite && target.existsSync()) {
    throw SecretExists(secretNamespace);
  }

  final encrypted = await encryptSecretV2(
    plaintext: secret,
    key: secretsPassword,
    kind: detectSecretKind(secret),
    created: DateTime.now().toUtc(),
  );

  await _writeSecretAtomic(secretsDir, secretNamespace, encrypted,
      key: secretsPassword,
      plaintext: secret,
      beforeRename: () {
        if (!overwrite && target.existsSync()) {
          throw SecretExists(secretNamespace);
        }
      });
}

/// Writes [encrypted] to `secrets/<name>` atomically: a new temporary file
/// `secrets/.tmp-<random>` (created empty, mode 600, before any content is
/// written) is written, read back and decrypted with [key]; the plaintext
/// must equal [plaintext]. Then [beforeRename] runs (it may throw to stop),
/// the temporary file is renamed onto `secrets/<name>` and set to mode 400.
/// The temporary file is removed on any error.
Future<void> _writeSecretAtomic(
  Directory secretsDir,
  String name,
  Uint8List encrypted, {
  required String key,
  required String plaintext,
  void Function()? beforeRename,
}) async {
  final target = File('${secretsDir.path}/$name');
  final tmpFile = File('${secretsDir.path}/.tmp-${randomHex(8)}');
  try {
    // Created empty and restricted before any content is written.
    await tmpFile.create(exclusive: true);
    await _chmod('600', tmpFile.path);
    final raf = await tmpFile.open(mode: FileMode.writeOnly);
    try {
      await raf.writeFrom(encrypted);
      await raf.flush();
    } finally {
      await raf.close();
    }

    final readBack = await tmpFile.readAsBytes();
    final check = await decryptSecret(readBack, key: key);
    if (check.plaintext != plaintext) {
      throw FileSystemException(
          'Secret "$name" did not read back correctly', tmpFile.path);
    }

    beforeRename?.call();
    await tmpFile.rename(target.path);
    await _chmod('400', target.path);
  } catch (_) {
    if (tmpFile.existsSync()) tmpFile.deleteSync();
    rethrow;
  }
}

/// The outcome of [migrateSecret] for one file.
enum MigrateStatus {
  /// The file was written again as v2 with the new key.
  converted,

  /// Nothing to do: the file is v2 and already opens with the new key (or
  /// is v2 and no new key was given).
  skipped,

  /// The file could not be migrated and was left unchanged; see
  /// [MigrateResult.reason].
  failed,
}

/// The result of [migrateSecret]. Never contains a value or a key.
class MigrateResult {
  const MigrateResult(this.name, this.status, {this.format, this.reason});

  final String name;
  final MigrateStatus status;

  /// The format of the file before the migration; null when it could not be
  /// read.
  final SecretFileFormat? format;

  /// Why the file failed (or why it was skipped).
  final String? reason;

  @override
  String toString() => 'MigrateResult($name, ${status.name}'
      '${format != null ? ', ${format!.name}' : ''}'
      '${reason != null ? ', $reason' : ''})';
}

/// Rewrites `secrets/<name>` as a v2 file encrypted with [newKey].
///
/// The file is decrypted with [oldKey] (a legacy base64 file needs no key).
/// The `kind` of a v2 file is kept; for a legacy file it is detected like
/// [saveSecret] does. `created` is kept from a v2 header; for a legacy file
/// it is the modification time of the old file. The file is replaced with
/// the same atomic write as [saveSecret] (temporary file, read back and
/// compared, rename, mode 400), and only when its content did not change
/// since it was read. No plaintext and no backup copy is written.
///
/// Returns [MigrateStatus.skipped] for a v2 file when [newKey] equals
/// [oldKey], or when [newKey] already opens it (so an interrupted key change
/// can be run again). Returns [MigrateStatus.failed] with a reason, and
/// leaves the file unchanged, when it cannot be read, decrypted or written.
Future<MigrateResult> migrateSecret(
  Directory workingDir,
  String name, {
  required String oldKey,
  required String newKey,
}) async {
  _checkSecretName(name);
  final secretsDir = _secretsDir(workingDir);
  final file = File('${secretsDir.path}/$name');
  SecretFileFormat? format;
  try {
    if (FileSystemEntity.isLinkSync(file.path)) {
      return MigrateResult(name, MigrateStatus.failed,
          reason: 'is a symbolic link, not changed');
    }
    if (!file.existsSync()) {
      return MigrateResult(name, MigrateStatus.failed, reason: 'not found');
    }
    final modified = file.lastModifiedSync();
    final bytes = await file.readAsBytes();
    format = detectSecretFormat(bytes);

    if (format == SecretFileFormat.v2) {
      if (newKey == oldKey) {
        return MigrateResult(name, MigrateStatus.skipped,
            format: format, reason: 'already v2');
      }
      try {
        await decryptSecret(bytes, key: newKey);
        return MigrateResult(name, MigrateStatus.skipped,
            format: format, reason: 'already encrypted with the new key');
      } on SecretCodecException {
        // Not yet under the new key: decrypt with the old key below.
      }
    }

    final decrypted = await decryptSecret(bytes, key: oldKey);
    final plaintext = decrypted.plaintext;
    final encrypted = await encryptSecretV2(
      plaintext: plaintext,
      key: newKey,
      kind: decrypted.kind ?? detectSecretKind(plaintext),
      created: decrypted.created ?? modified.toUtc(),
    );

    await _writeSecretAtomic(secretsDir, name, encrypted,
        key: newKey,
        plaintext: plaintext,
        beforeRename: () {
          final current = file.readAsBytesSync();
          if (!_sameBytes(current, bytes)) {
            throw FileSystemException(
                'Secret "$name" changed during the migration', file.path);
          }
        });
    return MigrateResult(name, MigrateStatus.converted, format: format);
  } on SecretCodecException catch (e) {
    return MigrateResult(name, MigrateStatus.failed,
        format: format, reason: e.message);
  } on FileSystemException catch (e) {
    return MigrateResult(name, MigrateStatus.failed,
        format: format,
        reason: '${e.message}${e.osError != null ? ': ${e.osError!.message}' : ''}');
  } on ArgumentError catch (e) {
    return MigrateResult(name, MigrateStatus.failed,
        format: format, reason: 'invalid ${e.name ?? 'argument'}: ${e.message}');
  }
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The format label `nix-infra secrets list` prints for a file.
String secretFormatLabel(SecretFileFormat format) => switch (format) {
      SecretFileFormat.v2 => 'v2',
      SecretFileFormat.opensslSalted => 'openssl',
      SecretFileFormat.legacyBase64 => 'plain',
      SecretFileFormat.unknown => 'unknown',
    };

/// Formats [time] as UTC ISO 8601 with seconds, like the v2 `created` field.
String formatSecretTime(DateTime time) {
  final t = time.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-${two(t.day)}'
      'T${two(t.hour)}:${two(t.minute)}:${two(t.second)}Z';
}

/// One line of `nix-infra secrets list`. No value and no key is read to
/// build it.
class SecretListRow {
  const SecretListRow({
    required this.name,
    required this.format,
    this.kind,
    this.created,
    this.modified,
    this.secretFormat,
  });

  final String name;

  /// `v2`, `openssl`, `plain`, `unknown` or `link`.
  final String format;

  /// The `kind` of a v2 file, `(bad header)` when the v2 header cannot be
  /// parsed, else null.
  final String? kind;

  /// The `created` time of a v2 file, else null.
  final DateTime? created;

  /// The modification time of a regular file; null for a symbolic link.
  final DateTime? modified;

  /// The detected format; null for a symbolic link.
  final SecretFileFormat? secretFormat;

  bool get isLink => secretFormat == null;
}

/// Builds the list row of one entry in the secrets folder.
///
/// [bytes] is the content of a regular file, or null when it could not be
/// read; [isLink] is true for a symbolic link (which is not followed). Only
/// the format is detected and the v2 header is parsed; nothing is decrypted.
SecretListRow buildSecretListRow(
  String name, {
  Uint8List? bytes,
  bool isLink = false,
  DateTime? modified,
}) {
  if (isLink) {
    return SecretListRow(name: name, format: 'link');
  }
  final format =
      bytes == null ? SecretFileFormat.unknown : detectSecretFormat(bytes);
  String? kind;
  DateTime? created;
  if (format == SecretFileFormat.v2) {
    try {
      final header = parseSecretV2Header(bytes!);
      kind = header.kind;
      created = header.created;
    } on SecretFormatUnknown {
      kind = '(bad header)';
    }
  }
  return SecretListRow(
    name: name,
    format: secretFormatLabel(format),
    kind: kind,
    created: created,
    modified: modified,
    secretFormat: format,
  );
}

/// The rows for every entry in `secrets/` whose name does not start with
/// `.`, sorted by name. Regular files are read (not decrypted); symbolic
/// links are listed as `link` and not followed; other entries (folders) are
/// left out. Returns an empty list when the folder does not exist.
List<SecretListRow> listSecretFiles(Directory workingDir) {
  final secretsDir = _secretsDir(workingDir);
  if (!secretsDir.existsSync()) return [];
  final rows = <SecretListRow>[];
  for (final entry in secretsDir.listSync(followLinks: false)) {
    final name = entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
    if (name.startsWith('.')) continue;
    if (entry is Link) {
      rows.add(buildSecretListRow(name, isLink: true));
      continue;
    }
    if (entry is! File) continue;
    Uint8List? bytes;
    DateTime? modified;
    try {
      modified = entry.lastModifiedSync().toUtc();
      bytes = entry.readAsBytesSync();
    } on FileSystemException {
      bytes = null;
    }
    rows.add(buildSecretListRow(name, bytes: bytes, modified: modified));
  }
  rows.sort((a, b) => a.name.compareTo(b.name));
  return rows;
}

/// Formats [rows] as aligned columns NAME, FORMAT, KIND, CREATED, MODIFIED
/// with a header line. Empty cells are `-`.
List<String> formatSecretListRows(List<SecretListRow> rows) {
  final table = <List<String>>[
    ['NAME', 'FORMAT', 'KIND', 'CREATED', 'MODIFIED'],
    for (final row in rows)
      [
        row.name,
        row.format,
        row.kind ?? '-',
        row.created != null ? formatSecretTime(row.created!) : '-',
        row.modified != null ? formatSecretTime(row.modified!) : '-',
      ],
  ];
  final widths = List.filled(5, 0);
  for (final cells in table) {
    for (var i = 0; i < cells.length; i++) {
      widths[i] = max(widths[i], cells[i].length);
    }
  }
  return [
    for (final cells in table)
      [
        for (var i = 0; i < cells.length; i++)
          i == cells.length - 1 ? cells[i] : cells[i].padRight(widths[i]),
      ].join('  '),
  ];
}

/// Reads and decrypts `secrets/<name>` (v2, legacy OpenSSL or legacy
/// base64). The first file of a legacy format prints a warning.
///
/// Throws [SecretNotFound] when the file does not exist, and passes through
/// [SecretDecryptFailed], [SecretKeyMismatch] and [SecretFormatUnknown].
Future<String> readSecret(
    Directory workingDir, String secretsPassword, String secretNamespace,
    {bool debug = false}) async {
  _checkSecretName(secretNamespace);
  final secretsDir = _secretsDir(workingDir);
  final secretFile = File('${secretsDir.path}/$secretNamespace');

  final Uint8List bytes;
  try {
    bytes = await secretFile.readAsBytes();
  } on PathNotFoundException {
    throw SecretNotFound(secretNamespace);
  }

  final result = await decryptSecret(bytes, key: secretsPassword);
  if (result.format != SecretFileFormat.v2) {
    _warnLegacySecrets(secretsDir);
  }

  // Earlier versions decrypted with `openssl enc -d` and returned the
  // process_run `outText` of it, which splits the output into lines and
  // joins them with '\n': CRLF and CR become LF and the last line break is
  // removed. Return exactly that value, so deployed secrets do not change.
  return const LineSplitter().convert(result.plaintext).join('\n');
}

/// Prints one warning per process that lists the files in [secretsDir] of
/// each old format. Only names are printed, no values.
void _warnLegacySecrets(Directory secretsDir) {
  if (_legacyWarningShown) return;
  _legacyWarningShown = true;

  final names = <SecretFileFormat, List<String>>{};
  for (final entry in secretsDir.listSync()) {
    if (entry is! File) continue;
    final name = entry.uri.pathSegments.last;
    if (name.startsWith('.')) continue;
    try {
      final format = detectSecretFormat(entry.readAsBytesSync());
      names.putIfAbsent(format, () => []).add(name);
    } on FileSystemException {
      // Not readable: not listed.
    }
  }

  String? warning(SecretFileFormat format, String problem) {
    final files = names[format];
    if (files == null) return null;
    files.sort();
    return 'WARNING! These secret files $problem: '
        '${files.map(quoteForMessage).join(', ')}. '
        'A coming release will refuse this format. '
        'Run: nix-infra secrets migrate';
  }

  secretWarningSink([
    warning(SecretFileFormat.legacyBase64, 'are not encrypted (base64 only)'),
    warning(SecretFileFormat.opensslSalted,
        'have no protection against changes (OpenSSL)'),
  ].nonNulls.join('\n'));
}

/// Loads a secret for deployment to [nodeName].
///
/// Returns null and prints a warning when the secret does not exist. Any
/// other error (wrong key, damaged file, unknown format) prints an error
/// without the value and is rethrown, so the deployment of the node stops.
Future<String?> loadSecretForDeploy(
    Directory workingDir, String secretsPwd, String secretName,
    {required String nodeName}) async {
  try {
    return await readSecret(workingDir, secretsPwd, secretName);
  } on SecretNotFound {
    echo(
        "WARNING! Secret '$secretName' not found in secrets directory, skipping deployment to $nodeName");
    // No value on the command line: `ps` and the shell history show it.
    final nameArg = shellQuote(secretName, what: 'secret name');
    echo(
        '  Add it with: nix-infra secrets store --name=$nameArg --secret-file=<file>');
    return null;
  } catch (err) {
    final reason = err is SecretCodecException ? err.message : '$err';
    echo("ERROR! Secret '$secretName' could not be read: $reason");
    rethrow;
  }
}

/// The command that encrypts its stdin on a node into
/// `/root/secrets/<secretName>`.
String encryptSecretCommand(String secretName) {
  _checkSecretName(secretName);
  final remotePath =
      shellQuote('/root/secrets/$secretName', what: 'secret name');
  return 'systemd-creds encrypt - $remotePath';
}

/// Encrypts [secret] on [node] into `/root/secrets/<secretName>`. The value
/// goes to `systemd-creds` on stdin, never on a command line.
Future<void> deploySecretOnRemote(
  Directory workingDir,
  String secretName,
  String secret,
  ClusterNode node, {
  required SSHClient sshClient,
  bool debug = false,
}) async {
  final errors = StringBuffer();
  final exitCode = await runSsh(
    workingDir,
    node,
    encryptSecretCommand(secretName),
    stdin: Stream.value(utf8.encode(secret)),
    onStdout: debug ? stdout.write : null,
    onStderr: errors.write,
  );
  if (debug) stderr.write(errors);
  if (exitCode != 0) {
    // stderr does not hold the value.
    final text = '$errors'.trim();
    throw Exception('Encrypting the secret "$secretName" failed on '
        '${node.name} (exit $exitCode)${text.isEmpty ? '' : ':\n$text'}');
  }
}

/// Reads and decrypts the secrets in [secretNames] for deployment to
/// [nodeName], and replaces the placeholders in their values with
/// [substitutions]. Nothing is sent to the node.
///
/// Returns the values by name, each name once. A missing secret is left out
/// with a warning (see [loadSecretForDeploy]); any other error is thrown, so
/// the deployment stops before anything is written to the node.
Future<Map<String, String>> loadSecretsForDeploy(
  Directory workingDir,
  String secretsPwd,
  Iterable<String> secretNames, {
  required String nodeName,
  required Map<String, String> substitutions,
}) async {
  final secrets = <String, String>{};
  for (final secretName in secretNames.toSet()) {
    final secret = await loadSecretForDeploy(workingDir, secretsPwd, secretName,
        nodeName: nodeName);
    if (secret == null) continue;
    secrets[secretName] = substitute(secret, substitutions);
  }
  return secrets;
}

/// Encrypts each of [secrets] (values by name, see [loadSecretsForDeploy])
/// on [node] into `/root/secrets/<name>` with `systemd-creds encrypt`.
Future<void> deploySecretsOnNode(
  Directory workingDir,
  ClusterNode node,
  Map<String, String> secrets,
  SSHClient sshClient, {
  bool debug = false,
}) async {
  final sftp = await sshClient.sftp();
  try {
    await sftpMkDir(sftp, '/root/secrets');
  } finally {
    // The SSH client belongs to the caller: close only the SFTP session.
    await closeSftpQuietly(sftp);
  }

  if (secrets.isEmpty) return;
  if (debug) echoDebug("Deploy secrets on node ${node.name}");
  if (debug) echoDebug('Secrets: ${secrets.keys.toList()}');
  for (final entry in secrets.entries) {
    await deploySecretOnRemote(workingDir, entry.key, entry.value, node,
        sshClient: sshClient);
  }
}

/// The folder of the deployed secrets on a node.
const remoteSecretsFolder = '/root/secrets';

/// The names of the secrets that the configuration of each node refers to,
/// by node name.
///
/// Null for a node whose configuration (`nodes/<name>.nix`) does not exist:
/// then it is not known which secrets the node uses, and none may be removed.
typedef ExpectedSecrets = Map<String, List<String>?>;

/// The names of the files in [folder] on the node that are not in
/// [expectedSecrets], sorted.
Future<List<String>> _listUnusedSecrets(
    SftpClient sftp, Iterable<String> expectedSecrets, String folder) async {
  final List<SftpName> files;
  try {
    files = await sftp.listdir(folder);
  } on SftpStatusError catch (e) {
    if (e.code == 2) return []; // 2 = file not found
    rethrow;
  }
  final keep = expectedSecrets.toSet();
  return [
    for (final file in files)
      if (!file.attr.isDirectory && !keep.contains(file.filename))
        file.filename,
  ]..sort();
}

/// The names of the secrets on the node that [removeUnusedSecretsOnNode]
/// would remove. Changes nothing.
Future<List<String>> unusedSecretsOnNode(
  SSHClient sshClient,
  Iterable<String> expectedSecrets, {
  String folder = remoteSecretsFolder,
}) async {
  final sftp = await sshClient.sftp();
  try {
    return await _listUnusedSecrets(sftp, expectedSecrets, folder);
  } finally {
    // The SSH client belongs to the caller: close only the SFTP session.
    await closeSftpQuietly(sftp);
  }
}

/// Removes the secrets on the node that are not in [expectedSecrets], the
/// names that the node configuration refers to. Prints and returns the names
/// of the removed ones.
///
/// Call it only after a successful `nixos-rebuild`: until then the node runs
/// a configuration that may use them. `rebuildAndRemoveUnusedSecrets`
/// (lib/secret_cleanup.dart) does both.
///
/// A secret that is missing locally is still in [expectedSecrets], so its
/// copy on the node is kept. [folder] is a seam for the tests.
Future<List<String>> removeUnusedSecretsOnNode(
  SSHClient sshClient,
  Iterable<String> expectedSecrets, {
  required String nodeName,
  String folder = remoteSecretsFolder,
}) async {
  final sftp = await sshClient.sftp();
  try {
    final unused = await _listUnusedSecrets(sftp, expectedSecrets, folder);
    for (final name in unused) {
      await sftp.remove('$folder/$name');
      echo('Removed the unused secret ${quoteForMessage(name)} '
          'from $nodeName');
    }
    return unused;
  } finally {
    // The SSH client belongs to the caller: close only the SFTP session.
    await closeSftpQuietly(sftp);
  }
}
