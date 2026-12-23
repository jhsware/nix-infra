import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:nix_infra/ssh.dart';
import 'package:dartssh2/dartssh2.dart';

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

/// The path of a file of [node] in the `private` folder of the intermediate
/// CA, without the end `.key.pem`, `.csr.pem` or `.cert.pem`.
String _nodeCertPath(
    Directory intermediateCaDir, ClusterNode node, CertType cert) {
  final certType = cert == CertType.tls ? 'client' : 'peer';
  return '${intermediateCaDir.path}/private/'
      '${checkPathSegment(node.name, 'node name')}-$certType-tls';
}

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
  Future<void> run(String program, List<String> arguments) => runLocal(
      program, arguments,
      debug: debug,
      environment: {'INTERMEDIATE_CA_PASS': passwordIntermediateCa});

  // Every node is checked before a file is made.
  final subjectAltNames = <ClusterNode, String>{};
  for (final node in nodes) {
    checkPathSegment(node.name, 'node name');
    final String address;
    try {
      address = checkIpAddress(node.ipAddr, 'address');
    } on UnsafeValueException {
      throw UnsafeValueException(
          'the address of node ${jsonEncode(node.name)}',
          'certificates need an IP address. Set `ip` of the node in '
              'servers.yaml to its IP address, not to a host name',
          value: node.ipAddr);
    }
    subjectAltNames[node] = 'IP:$address, IP:127.0.0.1';
  }

  echo("Generating certificate chain");
  final intermediateCaDir = Directory('${workingDir.path}/ca/intermediate');

  final caChainCert = File('${intermediateCaDir.path}/certs/ca-chain.cert.pem');
  if (caChainCert.existsSync()) {
    echo('...ca chain already exists');
  } else {
    final intermediateCaCertFile =
        File('${intermediateCaDir.path}/certs/intermediate.cert.pem');
    final caCertFile = File('${workingDir.path}/ca/certs/ca.cert.pem');

    caChainCert.writeAsStringSync([
      caCertFile.readAsStringSync(),
      intermediateCaCertFile.readAsStringSync(),
    ].join(''));
    await run('chmod', ['444', caChainCert.path]);
  }

  for (final MapEntry(key: node, value: subjectAltName)
      in subjectAltNames.entries) {
    final lockFile = File('${intermediateCaDir.path}/lockfile');
    while (lockFile.existsSync()) {
      if (lockFile
          .statSync()
          .changed
          .isBefore(DateTime.now().subtract(const Duration(seconds: 10)))) {
        await lockFile.delete();
      }
      await Future.delayed(const Duration(seconds: 1));
    }
    lockFile.writeAsStringSync(DateTime.now().toIso8601String());

    try {
      echo("Generating AUTH certs for ${node.name}");
      final confFile =
          File('${intermediateCaDir.path}/openssl-${node.name}.cnf');

      final openSslConfTemplate =
          File('${intermediateCaDir.path}/openssl.cnf').readAsStringSync();

      final openSslConfContent = openSslConfTemplate.replaceAll(
          '[%%SUBJ_ALT_NAME%%]', subjectAltName);
      // You can use this for debugging that subjectAltName is set correctly:
      // echo('******** ${node.name} ********');
      // echo(openSslConfContent);
      // echo('******************************');
      confFile.writeAsStringSync(openSslConfContent);

      for (final cert in certs) {
        final certType = cert == CertType.tls ? 'client' : 'peer';
        final certPath = _nodeCertPath(intermediateCaDir, node, cert);
        final keyFile = File('$certPath.key.pem');
        final csrFile = File('$certPath.csr.pem');
        final certFile = File('$certPath.cert.pem');

        if (!keyFile.existsSync()) {
          await run('openssl', ['genrsa', '-out', keyFile.path, '2048']);
          await run('chmod', ['400', keyFile.path]);
        } else {
          echo('...client key already exists for ${node.name}');
        }

        if (!csrFile.existsSync()) {
          // Create a config file for this node
          await run('openssl', [
            'req', '-config', confFile.path, //
            '-key', keyFile.path,
            '-subj',
            _subject(
              certEmail: certEmail,
              certCountryCode: certCountryCode,
              certStateProvince: certStateProvince,
              certCompany: certCompany,
              commonName: '${node.name} $certType tls',
            ),
            // Consider checking how to use the field added to openSslConfContent above
            '-addext', 'subjectAltName = $subjectAltName',
            '-new', '-sha256',
            '-out', csrFile.path,
            '-passin', 'env:INTERMEDIATE_CA_PASS',
            if (batch) '-batch',
          ]);
        } else {
          echo('...client tls CSR already exists for ${node.name}');
        }

        if (!certFile.existsSync()) {
          // Valid for 5 years
          await run('openssl', [
            'ca', '-config', confFile.path, //
            '-extensions', '${certType}_tls', '-days', '1835', '-notext',
            '-md', 'sha256',
            '-in', csrFile.path,
            '-out', certFile.path,
            '-passin', 'env:INTERMEDIATE_CA_PASS',
            '-batch',
          ]);
          await run('chmod', ['444', certFile.path]);
        } else {
          echo('...client tls cert already exists for ${node.name}');
        }

        // Remove the CSR file
        await csrFile.delete();
      }
      // Remove the temporary config file
      await confFile.delete();
    } finally {
      // Also after an error, or the next run waits until the lock is old.
      if (lockFile.existsSync()) {
        await lockFile.delete();
      }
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
