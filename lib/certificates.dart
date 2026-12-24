import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:nix_infra/ssh.dart';
import 'package:dartssh2/dartssh2.dart';

import 'package:nix_infra/certificate_info.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/local_process.dart';
import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/types.dart';

import 'templates/openssl_cnf_ca_orig.dart';
import 'templates/open_ssl_cnf_inter_orig.dart';

/// The value of `openssl req -subj` for a certificate of [commonName].
String _subject({
  required String certEmail,
  required String certCountryCode,
  required String certStateProvince,
  required String certCompany,
  required String commonName,
}) =>
    [
      for (final (type, value, what) in [
        ('C', certCountryCode, 'certificate country code'),
        ('ST', certStateProvince, 'certificate state or province'),
        ('O', certCompany, 'certificate company'),
        ('CN', commonName, 'certificate common name'),
        ('emailAddress', certEmail, 'certificate e-mail'),
      ])
        '/$type=${opensslSubjectValue(value, what: what)}'
    ].join();

Future<void> createCertificateAuthority(
  Directory workingDir,
  String passwordCa,
  String passwordIntermediateCa, {
  required String certEmail,
  required String certCountryCode,
  required String certStateProvince,
  required String certCompany,
  required bool batch,
  bool debug = false,
}) async {
  // Followed this guide:
  // https://jamielinux.com/docs/openssl-certificate-authority/create-the-root-pair.html
  echo('******************************************');
  echo('*** Create Local Certificate Authority ***');
  echo('******************************************');

  Future<void> run(String program, List<String> arguments) =>
      runLocal(program, arguments, debug: debug, environment: {
        'CA_PASS': passwordCa,
        'INTERMEDIATE_CA_PASS': passwordIntermediateCa,
      });
  // Built first: a value that cannot be used stops the command before a file
  // is made.
  String subjectOf(String ca) => _subject(
        certEmail: certEmail,
        certCountryCode: certCountryCode,
        certStateProvince: certStateProvince,
        certCompany: certCompany,
        commonName: '$certCompany $ca',
      );
  final rootSubject = subjectOf('Root CA');
  final intermediateSubject = subjectOf('Intermediate CA');

  final caDir = Directory('${workingDir.path}/ca');
  if (caDir.existsSync()) {
    echo('CA already exists, skipping creation');
  } else {
    echo('Creating CA');
    final config = openSslCnfCaOrig(
      caDir.path,
      certEmail: certEmail,
      certCountryCode: certCountryCode,
      certStateProvince: certStateProvince,
      certCompany: certCompany,
    );
    mkdir(caDir.path, names: ['certs', 'crl', 'newcerts', 'private']);
    File('${caDir.path}/index.txt').writeAsStringSync('');
    File('${caDir.path}/serial').writeAsStringSync('1000');
    File('${caDir.path}/openssl.cnf').writeAsStringSync(config);
    await run('chmod', ['700', '${caDir.path}/private']);
  }

  final caKeyFile = File('${caDir.path}/private/ca.key.pem');
  if (caKeyFile.existsSync()) {
    echo('Root CA key already exists, skipping creation');
  } else {
    echo('Creating root CA key');
    await run('openssl', [
      'genrsa', '-aes256', '-passout', 'env:CA_PASS', //
      '-out', caKeyFile.path, '4096',
    ]);
    await run('chmod', ['400', caKeyFile.path]);
  }

  final caCertFile = File('${caDir.path}/certs/ca.cert.pem');
  if (caCertFile.existsSync()) {
    echo('Root CA certificate already exists, skipping creation');
  } else {
    echo('Creating root CA certificate');
    await run('openssl', [
      'req', '-config', '${caDir.path}/openssl.cnf', //
      '-key', caKeyFile.path,
      '-subj', rootSubject,
      '-new', '-x509', '-days', '7300', '-sha256', '-extensions', 'v3_ca',
      '-out', caCertFile.path,
      '-passin', 'env:CA_PASS',
      if (batch) '-batch',
    ]);
    await run('chmod', ['444', caCertFile.path]);
  }

  final intermediateCaDir = Directory('${workingDir.path}/ca/intermediate');
  if (intermediateCaDir.existsSync()) {
    echo('Intermediate CA already exists, skipping creation');
  } else {
    echo('Creating intermediate CA');
    mkdir(caDir.path, names: 'intermediate');
    mkdir(intermediateCaDir.path,
        names: ['certs', 'crl', 'csr', 'newcerts', 'private']);
    File('${intermediateCaDir.path}/index.txt').writeAsStringSync('');
    File('${intermediateCaDir.path}/serial').writeAsStringSync('1000');
    File('${intermediateCaDir.path}/crlnumber').writeAsStringSync('1000');
    File('${intermediateCaDir.path}/openssl.cnf')
        .writeAsStringSync(openSslCnfInterOrig(
      intermediateCaDir.path,
      certEmail: certEmail,
      certCountryCode: certCountryCode,
      certStateProvince: certStateProvince,
      certCompany: certCompany,
    ));

    await run('chmod', ['700', '${intermediateCaDir.path}/private']);
  }

  final intermediateCaKeyFile =
      File('${intermediateCaDir.path}/private/intermediate.key.pem');
  if (intermediateCaKeyFile.existsSync()) {
    echo('Intermediate CA key already exists, skipping creation');
  } else {
    echo('Creating intermediate CA key ');
    await run('openssl', [
      'genrsa', '-aes256', '-passout', 'env:INTERMEDIATE_CA_PASS', //
      '-out', intermediateCaKeyFile.path, '4096',
    ]);
    await run('chmod', ['400', intermediateCaKeyFile.path]);
  }

  final intermediateCaCsrFile =
      File('${intermediateCaDir.path}/csr/intermediate.csr.pem');
  if (intermediateCaCsrFile.existsSync()) {
    echo('Intermediate CA CSR already exists, skipping creation');
  } else {
    echo('Creating intermediate CA CSR');
    await run('openssl', [
      'req', '-config', '${intermediateCaDir.path}/openssl.cnf', //
      '-new', '-sha256',
      '-key', intermediateCaKeyFile.path,
      '-subj', intermediateSubject,
      '-out', intermediateCaCsrFile.path,
      '-passin', 'env:INTERMEDIATE_CA_PASS',
      if (batch) '-batch',
    ]);
  }

  final intermediateCaCertFile =
      File('${intermediateCaDir.path}/certs/intermediate.cert.pem');
  if (intermediateCaCertFile.existsSync()) {
    echo('Intermediate CA certificate already exists, skipping creation');
  } else {
    echo('Creating intermediate CA certificate');
    await run('openssl', [
      'rsa', '-in', caKeyFile.path, '-passin', 'env:CA_PASS', //
      '-check', '-noout',
    ]);
    // Always -batch: the user has confirmed the command, and `openssl ca`
    // would wait for an answer on stdin that never comes.
    await run('openssl', [
      'ca', '-config', '${caDir.path}/openssl.cnf', //
      '-extensions', 'v3_intermediate_ca', '-days', '3650', '-notext',
      '-md', 'sha256',
      '-in', intermediateCaCsrFile.path,
      '-out', intermediateCaCertFile.path,
      '-passin', 'env:CA_PASS',
      '-batch',
    ]);
    await run('chmod', ['444', intermediateCaCertFile.path]);
  }

  echo('******************************************');
}

/// How long a node certificate is valid: 5 years.
const _nodeCertDays = 1835;

/// The name of the files of [node] for [cert], without the end `.key.pem`,
/// `.csr.pem` or `.cert.pem`.
String _nodeCertName(ClusterNode node, CertType cert) =>
    '${checkPathSegment(node.name, 'node name')}-${certTypeName(cert)}-tls';

/// The path of a file of [node] in the `private` folder of the intermediate
/// CA, without its end (see [_nodeCertName]).
String _nodeCertPath(
        Directory intermediateCaDir, ClusterNode node, CertType cert) =>
    '${intermediateCaDir.path}/private/${_nodeCertName(node, cert)}';

/// The address of [node] for its certificates. Throws when it is not an IP
/// address.
String _certificateAddress(ClusterNode node) {
  try {
    return checkIpAddress(node.ipAddr, 'address');
  } on UnsafeValueException {
    throw UnsafeValueException(
        'the address of node ${jsonEncode(node.name)}',
        'certificates need an IP address. Set `ip` of the node in '
            'servers.yaml to its IP address, not to a host name',
        value: node.ipAddr);
  }
}

/// Issues node certificates with the intermediate CA in [caDir].
class _NodeCertIssuer {
  _NodeCertIssuer(
    this.caDir, {
    required this.passwordIntermediateCa,
    required this.certEmail,
    required this.certCountryCode,
    required this.certStateProvince,
    required this.certCompany,
    required this.batch,
    required this.debug,
  });

  final Directory caDir;
  final String passwordIntermediateCa;
  final String certEmail;
  final String certCountryCode;
  final String certStateProvince;
  final String certCompany;
  final bool batch;
  final bool debug;

  File get chainFile => File('${caDir.path}/certs/ca-chain.cert.pem');

  Future<void> run(String program, List<String> arguments) => runLocal(
      program, arguments,
      debug: debug,
      environment: {'INTERMEDIATE_CA_PASS': passwordIntermediateCa});

  /// Makes the file with the certificates of both CAs, unless it exists.
  Future<void> createChain() async {
    if (chainFile.existsSync()) {
      echo('...ca chain already exists');
      return;
    }
    chainFile.writeAsStringSync([
      File('${caDir.parent.path}/certs/ca.cert.pem').readAsStringSync(),
      File('${caDir.path}/certs/intermediate.cert.pem').readAsStringSync(),
    ].join(''));
    await run('chmod', ['444', chainFile.path]);
  }

  /// Runs [body] with a new folder in [caDir] that only its owner can open,
  /// and removes the folder afterwards, also after an error.
  Future<T> withTempFolder<T>(Future<T> Function(Directory folder) body) async {
    final folder = caDir.createTempSync('.issue-'); // mode 0700
    try {
      return await body(folder);
    } finally {
      folder.deleteSync(recursive: true);
    }
  }

  /// Makes `<name>.key.pem`, unless it exists, and `<name>.cert.pem` for
  /// [node] in [folder]. Other files are made in [tempFolder].
  ///
  /// With [isRenewal] the CA may have issued a certificate with the same
  /// subject before.
  Future<void> issue(ClusterNode node, CertType cert,
      {required Directory folder,
      required Directory tempFolder,
      bool isRenewal = false}) async {
    final name = _nodeCertName(node, cert);
    final keyFile = File('${folder.path}/$name.key.pem');
    if (keyFile.existsSync()) {
      echo('...${certTypeName(cert)} key already exists for ${node.name}');
    } else {
      await run('openssl', ['genrsa', '-out', keyFile.path, '2048']);
      await run('chmod', ['400', keyFile.path]);
    }

    final subjectAltName =
        'IP:${_certificateAddress(node)}, IP:127.0.0.1';
    final config = File('${tempFolder.path}/openssl.cnf')
      ..writeAsStringSync(File('${caDir.path}/openssl.cnf')
          .readAsStringSync()
          .replaceAll('[%%SUBJ_ALT_NAME%%]', subjectAltName));
    final requestFile = File('${tempFolder.path}/$name.csr.pem');
    await run('openssl', [
      'req', '-config', config.path, //
      '-key', keyFile.path,
      '-subj',
      _subject(
        certEmail: certEmail,
        certCountryCode: certCountryCode,
        certStateProvince: certStateProvince,
        certCompany: certCompany,
        commonName: '${node.name} ${certTypeName(cert)} tls',
      ),
      '-addext', 'subjectAltName = $subjectAltName',
      '-new', '-sha256',
      '-out', requestFile.path,
      if (batch) '-batch',
    ]);

    final validity = await _validityArguments(node);
    final certFile = File('${folder.path}/$name.cert.pem');
    await _withLock(() async {
      if (isRenewal) _allowSameSubject();
      try {
        await run('openssl', [
          'ca', '-config', config.path, //
          '-extensions', '${certTypeName(cert)}_tls', ...validity, '-notext',
          '-md', 'sha256',
          '-in', requestFile.path,
          '-out', certFile.path,
          '-passin', 'env:INTERMEDIATE_CA_PASS',
          '-batch',
        ]);
      } catch (_) {
        // Or the next run takes what was written for a certificate.
        if (certFile.existsSync()) certFile.deleteSync();
        rethrow;
      }
    });
    await run('chmod', ['444', certFile.path]);
  }

  /// The options of `openssl ca` for the end date: [_nodeCertDays], but not
  /// later than that of the intermediate CA, because the certificate is not
  /// accepted after that.
  Future<List<String>> _validityArguments(ClusterNode node) async {
    final caEnd =
        (await readCertificate(File('${caDir.path}/certs/intermediate.cert.pem')))
            .notAfter;
    final now = DateTime.now();
    if (!now.isBefore(caEnd)) {
      throw Exception('The certificate of the intermediate CA expired on '
          '${dateText(caEnd)}: it cannot issue certificates any more.');
    }
    if (!now.add(const Duration(days: _nodeCertDays)).isAfter(caEnd)) {
      return ['-days', '$_nodeCertDays'];
    }
    echo('WARNING! The certificate of ${node.name} is valid until '
        '${dateText(caEnd)} only: the intermediate CA expires then.');
    // YYYYMMDDHHMMSSZ
    final text = caEnd.toIso8601String().split('.').first;
    return ['-enddate', '${text.replaceAll(RegExp('[^0-9]'), '')}Z'];
  }

  /// Lets `openssl ca` issue a certificate with the subject of one that is
  /// still valid. Only while the lock is held.
  ///
  /// The first `openssl ca` writes `unique_subject = yes` into this file, and
  /// from then on it wins over the config.
  void _allowSameSubject() {
    final file = File('${caDir.path}/index.txt.attr');
    final other = file.existsSync()
        ? file.readAsLinesSync().where((line) =>
            line.isNotEmpty &&
            !line.trimLeft().startsWith('unique_subject'))
        : const <String>[];
    file.writeAsStringSync(
        [...other, 'unique_subject = no', ''].join('\n'));
  }

  /// Runs [body] while no other nix-infra uses `index.txt` and `serial` of
  /// the CA.
  Future<void> _withLock(Future<void> Function() body) async {
    final lockFile = File('${caDir.path}/lockfile');
    while (true) {
      try {
        lockFile.createSync(exclusive: true);
        break;
      } on PathExistsException {
        final stat = lockFile.statSync();
        if (stat.type == FileSystemEntityType.notFound) continue;
        if (stat.changed.isBefore(
            DateTime.now().subtract(const Duration(seconds: 10)))) {
          // Left by a run that was killed: signing takes less than a second.
          try {
            lockFile.deleteSync();
          } on PathNotFoundException {
            // Another run removed it.
          }
          continue;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    try {
      await body();
    } finally {
      // Also after an error, or the next run waits until the lock is old.
      if (lockFile.existsSync()) await lockFile.delete();
    }
  }
}

/// Makes the certificates [certs] of [nodes] in the CA folder of [workingDir].
/// Files that exist are used as they are.
///
/// Throws before a file is made when an existing certificate has expired or
/// is for another address than the node has: [renewCerts] replaces it.
Future<void> generateCerts(
  Directory workingDir,
  Iterable<ClusterNode> nodes,
  Iterable<CertType> certs, {
  required String passwordIntermediateCa,
  required String certEmail,
  required String certCountryCode,
  required String certStateProvince,
  required String certCompany,
  required bool batch,
  bool debug = false,
}) async {
  final intermediateCaDir = Directory('${workingDir.path}/ca/intermediate');
  final issuer = _NodeCertIssuer(
    intermediateCaDir,
    passwordIntermediateCa: passwordIntermediateCa,
    certEmail: certEmail,
    certCountryCode: certCountryCode,
    certStateProvince: certStateProvince,
    certCompany: certCompany,
    batch: batch,
    debug: debug,
  );

  // Every node is checked before a file is made.
  final missing = <(ClusterNode, CertType)>[];
  final existing = <(ClusterNode, CertType)>[];
  for (final node in nodes) {
    checkPathSegment(node.name, 'node name');
    _certificateAddress(node);
    for (final cert in certs) {
      final certFile =
          File('${_nodeCertPath(intermediateCaDir, node, cert)}.cert.pem');
      (certFile.existsSync() ? existing : missing).add((node, cert));
    }
  }
  final problems = <String>[];
  final names = <String>{};
  for (final (node, cert) in existing) {
    final info = await readCertificate(
        File('${_nodeCertPath(intermediateCaDir, node, cert)}.cert.pem'));
    final problem = info.isExpiredAt(DateTime.now())
        ? 'expired on ${info.endDate}'
        : !info.isFor(node.ipAddr)
            ? 'is for the address ${info.addressText}, but the node has '
                '${node.ipAddr}'
            : null;
    if (problem == null) continue;
    names.add(node.name);
    problems
        .add('The ${certTypeName(cert)} certificate of ${node.name} $problem.');
  }
  if (problems.isNotEmpty) {
    throw Exception('${problems.join('\n')}\n'
        'Nothing was changed. Issue new certificates, and then run this '
        'command again: nix-infra cluster certs renew --issue-only '
        '--target="${names.join(' ')}"');
  }

  echo("Generating certificate chain");
  await issuer.createChain();
  for (final (node, cert) in existing) {
    echo('...${certTypeName(cert)} tls cert already exists for ${node.name}');
  }
  for (final (node, cert) in missing) {
    echo("Generating AUTH certs for ${node.name} (${certTypeName(cert)})");
    await issuer.withTempFolder((tempFolder) => issuer.issue(node, cert,
        folder: Directory('${intermediateCaDir.path}/private'),
        tempFolder: tempFolder));
  }
}

/// A certificate that [renewCerts] issued.
class RenewedCertificate {
  RenewedCertificate._(this.type, this.info, this.replaced, this._name,
      this._privateDir, this.replacedDir);

  final CertType type;

  /// The new certificate.
  final CertificateInfo info;

  /// The certificate that was in use before. It stays valid until its end
  /// date: nix-infra has no revocation.
  final CertificateInfo replaced;

  /// The folder where the key and the certificate of before are now.
  final Directory replacedDir;

  final String _name;
  final Directory _privateDir;

  /// The key and the certificate that are in use now.
  List<File> get files => [
        for (final end in _fileEnds) File('${_privateDir.path}/$_name$end'),
      ];
}

const _fileEnds = ['.key.pem', '.cert.pem'];

/// The folder for the files of [certificate] when they are not used any more.
Directory _replacedDir(Directory privateDir, CertificateInfo certificate) =>
    Directory('${privateDir.path}/replaced/'
        '${dateText(DateTime.now())}-${certificate.serial}');

/// Renames files. When one fails, the ones before it get their old names.
void _renameAll(List<(String from, String to)> renames) {
  final done = <(String, String)>[];
  try {
    for (final (from, to) in renames) {
      File(from).renameSync(to);
      done.add((from, to));
    }
  } catch (_) {
    for (final (from, to) in done.reversed) {
      File(to).renameSync(from);
    }
    rethrow;
  }
}

/// Issues new certificates [certs], with new keys, for [node], which has
/// them already.
///
/// The files that are in use change only when all new ones exist and
/// `openssl verify` accepts them. The old ones are then moved to
/// `private/replaced/<date>-<serial>/` in the CA folder; see
/// [putBackCerts]. Nothing is sent to [node].
Future<List<RenewedCertificate>> renewCerts(
  Directory workingDir,
  ClusterNode node,
  Iterable<CertType> certs, {
  required String passwordIntermediateCa,
  required String certEmail,
  required String certCountryCode,
  required String certStateProvince,
  required String certCompany,
  required bool batch,
  bool debug = false,
}) async {
  final intermediateCaDir = Directory('${workingDir.path}/ca/intermediate');
  final privateDir = Directory('${intermediateCaDir.path}/private');
  final issuer = _NodeCertIssuer(
    intermediateCaDir,
    passwordIntermediateCa: passwordIntermediateCa,
    certEmail: certEmail,
    certCountryCode: certCountryCode,
    certStateProvince: certStateProvince,
    certCompany: certCompany,
    batch: batch,
    debug: debug,
  );
  _certificateAddress(node);
  final replaced = {
    for (final cert in certs)
      cert: await readCertificate(
          File('${_nodeCertPath(intermediateCaDir, node, cert)}.cert.pem')),
  };

  echo('Issuing new certificates for ${node.name}');
  await issuer.createChain();
  return issuer.withTempFolder((tempFolder) async {
    final renewed = <RenewedCertificate>[];
    for (final MapEntry(key: cert, value: old) in replaced.entries) {
      await issuer.issue(node, cert,
          folder: tempFolder, tempFolder: tempFolder, isRenewal: true);
      final name = _nodeCertName(node, cert);
      final certFile = File('${tempFolder.path}/$name.cert.pem');
      final result = await readLocal('openssl',
          ['verify', '-CAfile', issuer.chainFile.path, certFile.path]);
      // Old versions of openssl exit with 0 for a certificate that fails.
      if (!result.trimRight().endsWith(': OK')) {
        throw Exception('`openssl verify` does not accept the new certificate '
            'of ${node.name}:\n${result.trim()}');
      }
      renewed.add(RenewedCertificate._(cert, await readCertificate(certFile),
          old, name, privateDir, _replacedDir(privateDir, old)));
    }

    for (final certificate in renewed) {
      certificate.replacedDir.createSync(recursive: true);
    }
    _renameAll([
      for (final RenewedCertificate(_name: name, :replacedDir) in renewed)
        for (final end in _fileEnds)
          if (File('${privateDir.path}/$name$end').existsSync())
            ('${privateDir.path}/$name$end', '${replacedDir.path}/$name$end'),
      for (final RenewedCertificate(_name: name) in renewed)
        for (final end in _fileEnds)
          ('${tempFolder.path}/$name$end', '${privateDir.path}/$name$end'),
    ]);
    return renewed;
  });
}

/// Undoes [renewCerts] in the CA folder: the certificates of before are in
/// use again, and those of [renewed] are moved to `private/replaced/`.
void putBackCerts(List<RenewedCertificate> renewed) {
  final renames = <(String, String)>[];
  for (final certificate in renewed) {
    final RenewedCertificate(
      _name: name,
      _privateDir: privateDir,
      :replacedDir
    ) = certificate;
    final unusedDir = _replacedDir(privateDir, certificate.info)
      ..createSync(recursive: true);
    for (final end in _fileEnds) {
      final inUse = '${privateDir.path}/$name$end';
      renames.add((inUse, '${unusedDir.path}/$name$end'));
      if (File('${replacedDir.path}/$name$end').existsSync()) {
        renames.add(('${replacedDir.path}/$name$end', inUse));
      }
    }
  }
  _renameAll(renames);
  for (final certificate in renewed) {
    if (certificate.replacedDir.listSync().isEmpty) {
      certificate.replacedDir.deleteSync();
    }
  }
}

Future<void> deployEtcdCertsOnClusterNode(
  Directory workingDir,
  Iterable<ClusterNode> nodes,
  Iterable<CertType> certs, {
  bool debug = false,
}) async {
  for (final node in nodes) {
    final intermediateCaDir = Directory('${workingDir.path}/ca/intermediate');

    final files = <File>[];
    files.add(File('${intermediateCaDir.path}/certs/ca-chain.cert.pem'));

    for (final cert in certs) {
      final certPath = _nodeCertPath(intermediateCaDir, node, cert);
      files.add(File('$certPath.key.pem'));
      files.add(File('$certPath.cert.pem'));
    }
    echo('Deploying certs to ${node.name} (${node.ipAddr})');
    final identities = await identitiesOf(workingDir, node);
    final sshClient = await getSshClient(
        workingDir, node, await SSHSocket.connect(node.ipAddr, 22),
        username: 'root', identities: identities);
    final sftp = await sshClient.sftp();
    final stat =
        await sftp.stat('/root/certs').catchError((err) => SftpFileAttrs());
    if (!stat.isDirectory) {
      await sftp.mkdir('/root/certs');
    }
    for (final file in files) {
      if (debug) echoDebug('- ${fileName(file)}');
      final absFilePath = '/root/certs/${fileName(file)}';
      final stat =
          await sftp.stat(absFilePath).catchError((err) => SftpFileAttrs());
      if (stat.isFile) {
        await sftp.remove(absFilePath);
      }
      final remoteFile = await sftp.open(absFilePath,
          mode: SftpFileOpenMode.create |
              SftpFileOpenMode.write |
              SftpFileOpenMode.truncate);
      await remoteFile.write(file.openRead().cast());
      await remoteFile.close();
    }
    await closeSftpQuietly(sftp);

    // Set proper permissions on certs
    final shell = await getSshShell(sshClient);
    final script = """\\
    chmod 400 /root/certs/*
    chmod 700 /root/certs
    exit 0;
    """;
    shell.write(Uint8List.fromList(utf8.encode(script)));
    await shell.done;
    await closeSshQuietly(sshClient);
  }
}
