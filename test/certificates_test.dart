// createCertificateAuthority and generateCerts of lib/certificates.dart with
// the real `openssl`: the certificates for ordinary values, and for paths,
// names and fields with characters that a shell or OpenSSL reads.
//
// Skipped when `openssl` is missing.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/certificates.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

const _caPass = r"ca 'pass' $1";
const _intermediatePass = 'intermediate-pass-1';

bool _hasOpenssl() {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

String _openssl(List<String> arguments) {
  final result = Process.runSync('openssl', arguments,
      stdoutEncoding: utf8, stderrEncoding: utf8);
  expect(result.exitCode, 0, reason: '$arguments\n${result.stderr}');
  return result.stdout as String;
}

/// The fields of the subject of the certificate [file], not escaped:
/// `O=<company>`.
List<String> _subjectOf(String file) => _openssl([
      'x509', '-in', file, '-noout', '-subject', //
      '-nameopt', 'sep_multiline,sname,utf8',
    ]).split('\n').skip(1).map((l) => l.trim()).where((l) => l.isNotEmpty).toList();

/// The lines of the extensions of the certificate [file], without the key
/// ids, which differ for each key.
List<String> _extensionsOf(String file) {
  final lines = _openssl(['x509', '-in', file, '-noout', '-text'])
      .split('\n')
      .map((l) => l.trim())
      .toList();
  final start = lines.indexOf('X509v3 extensions:') + 1;
  return lines
      .sublist(
          start,
          lines.indexWhere(
              (l) => l.startsWith('Signature Algorithm:'), start))
      .where((l) => !RegExp(r'^(keyid:)?([0-9A-F]{2}:){4,}').hasMatch(l))
      .toList();
}

const _caExtensions = [
  'X509v3 Subject Key Identifier:',
  'X509v3 Authority Key Identifier:',
  'X509v3 Basic Constraints: critical',
];
const _caKeyUsage = [
  'X509v3 Key Usage: critical',
  'Digital Signature, Certificate Sign, CRL Sign',
];

List<String> _clientExtensions(String ip) => [
      'X509v3 Basic Constraints:',
      'CA:FALSE',
      'Netscape Cert Type:',
      'SSL Client',
      'Netscape Comment:',
      'OpenSSL Generated Client Certificate',
      'X509v3 Subject Key Identifier:',
      'X509v3 Authority Key Identifier:',
      'X509v3 Key Usage: critical',
      'Digital Signature, Non Repudiation, Key Encipherment',
      'X509v3 Extended Key Usage:',
      'TLS Web Server Authentication, TLS Web Client Authentication',
      'X509v3 Subject Alternative Name:',
      'IP Address:$ip, IP Address:127.0.0.1',
    ];

/// The issuer of the intermediate CA is in the extensions of a peer
/// certificate; [rootName] is its one-line form.
List<String> _peerExtensions(String ip, String rootName) => [
      'X509v3 Basic Constraints:',
      'CA:FALSE',
      'Netscape Cert Type:',
      'SSL Server',
      'Netscape Comment:',
      'OpenSSL Generated Server Certificate',
      'X509v3 Subject Key Identifier:',
      'X509v3 Authority Key Identifier:',
      'DirName:$rootName',
      'serial:10:00',
      'X509v3 Key Usage: critical',
      'Digital Signature, Key Encipherment',
      'X509v3 Extended Key Usage:',
      'TLS Web Server Authentication, TLS Web Client Authentication',
      'X509v3 Subject Alternative Name:',
      'IP Address:$ip, IP Address:127.0.0.1',
    ];

/// A project folder with its certificates.
class _Project {
  _Project(String folder, {required this.company, required this.batch}) {
    temp = Directory.systemTemp.createTempSync('nix_infra_certs_');
    dir = Directory(path.join(temp.path, folder))..createSync();
  }

  late final Directory temp;
  late final Directory dir;
  final String company;
  final bool batch;

  String file(String name) => '${dir.path}/ca/$name';

  Future<void> createCa({String? company}) => createCertificateAuthority(
        dir,
        _caPass,
        _intermediatePass,
        certEmail: 'ops@example.com',
        certCountryCode: 'SE',
        certStateProvince: 'Stockholm',
        certCompany: company ?? this.company,
        batch: batch,
      );

  Future<void> createNodeCerts(String name, String ip,
          {String password = _intermediatePass}) =>
      generateCerts(
        dir,
        [ClusterNode(name, ip, 1, 'test-key')],
        [CertType.tls, CertType.peer],
        passwordIntermediateCa: password,
        certEmail: 'ops@example.com',
        certCountryCode: 'SE',
        certStateProvince: 'Stockholm',
        certCompany: company,
        batch: batch,
      );

  List<String> subject(String commonName) => [
        'C=SE', 'ST=Stockholm', 'O=$company', //
        'CN=$commonName', 'emailAddress=ops@example.com',
      ];

  /// Checks the subject of every certificate, and that a node certificate is
  /// signed by the chain.
  void expectCertificates(String nodeName) {
    expect(_subjectOf(file('certs/ca.cert.pem')), subject('$company Root CA'));
    expect(_subjectOf(file('intermediate/certs/intermediate.cert.pem')),
        subject('$company Intermediate CA'));
    for (final type in ['client', 'peer']) {
      final cert = file('intermediate/private/$nodeName-$type-tls.cert.pem');
      expect(_subjectOf(cert), subject('$nodeName $type tls'));
      expect(
          _openssl([
            'verify', '-CAfile', file('certs/ca.cert.pem'), //
            '-untrusted', file('intermediate/certs/intermediate.cert.pem'),
            cert,
          ]),
          endsWith(': OK\n'));
    }
  }

  /// The files that [generateCerts] removes again.
  List<String> get leftovers => [
        for (final entity in Directory(file('intermediate')).listSync(
            recursive: true))
          if (RegExp(r'(/lockfile|-tls\.csr\.pem|/openssl-[^/]*\.cnf)$')
              .hasMatch(entity.path))
            path.basename(entity.path),
      ];

  void delete() => temp.deleteSync(recursive: true);
}

Matcher _throwsText(Object text) =>
    throwsA(isA<Exception>().having((e) => '$e', 'text', text));

void main() {
  final skip = _hasOpenssl() ? false : 'openssl not found';
  const timeout = Timeout(Duration(minutes: 5));

  group('ordinary values', () {
    late _Project project;

    setUpAll(() async {
      project = _Project('project', company: 'Example AB', batch: true);
      await project.createCa();
      await project.createNodeCerts('node001', '192.0.2.10');
    });
    tearDownAll(() => project.delete());

    // The expected values are what nix-infra gave when it ran openssl from
    // command strings.
    test('the certificates are the same as before', () {
      project.expectCertificates('node001');

      expect(_extensionsOf(project.file('certs/ca.cert.pem')),
          [..._caExtensions, 'CA:TRUE', ..._caKeyUsage]);
      expect(
          _extensionsOf(
              project.file('intermediate/certs/intermediate.cert.pem')),
          [..._caExtensions, 'CA:TRUE, pathlen:0', ..._caKeyUsage]);
      expect(
          _extensionsOf(project
              .file('intermediate/private/node001-client-tls.cert.pem')),
          _clientExtensions('192.0.2.10'));
      expect(
          _extensionsOf(
              project.file('intermediate/private/node001-peer-tls.cert.pem')),
          _peerExtensions(
              '192.0.2.10',
              '/C=SE/ST=Stockholm/O=Example AB/CN=Example AB Root CA'
                  '/emailAddress=ops@example.com'));
    });

    test('the keys and certificates are read-only', () {
      for (final (name, mode) in [
        ('private/ca.key.pem', 'r--------'),
        ('certs/ca.cert.pem', 'r--r--r--'),
        ('intermediate/private/intermediate.key.pem', 'r--------'),
        ('intermediate/certs/intermediate.cert.pem', 'r--r--r--'),
        ('intermediate/certs/ca-chain.cert.pem', 'r--r--r--'),
        ('intermediate/private/node001-client-tls.key.pem', 'r--------'),
        ('intermediate/private/node001-client-tls.cert.pem', 'r--r--r--'),
      ]) {
        expect(File(project.file(name)).statSync().modeString(), mode,
            reason: name);
      }
      for (final dir in ['private', 'intermediate/private']) {
        expect(Directory(project.file(dir)).statSync().modeString(),
            'rwx------');
      }
    });

    test('no temporary file is left', () {
      expect(project.leftovers, isEmpty);
    });
  }, skip: skip, timeout: timeout);

  group('unusual values', () {
    late _Project project;
    const nodeName = "node 'one'";

    setUpAll(() async {
      // Not batch: openssl must not wait for an answer.
      project = _Project(r"my project's $folder #1 `x`",
          company: r'A/B = C + "D" \ $HOME #1', batch: false);
      await project.createCa();
      await project.createNodeCerts(nodeName, '2001:db8::1');
    });
    tearDownAll(() => project.delete());

    test('every value is in the certificates as it was given', () {
      project.expectCertificates(nodeName);
      expect(
          _extensionsOf(project
              .file('intermediate/private/$nodeName-client-tls.cert.pem')),
          _clientExtensions('2001:DB8:0:0:0:0:0:1'));
      expect(project.leftovers, isEmpty);
    });

    test('a node name that is not a file name is refused', () async {
      for (final name in ['../x', '..', 'a/b', '', 'a\nb']) {
        await expectLater(project.createNodeCerts(name, '192.0.2.1'),
            _throwsText(startsWith('Unsafe value for node name ')),
            reason: name);
      }
      expect(project.leftovers, isEmpty);
    });

    test('a node with a host name: certificates need an IP address', () async {
      await expectLater(
          project.createNodeCerts('web-1', 'web-1.example.com'),
          _throwsText(allOf(
              contains('"web-1" "web-1.example.com"'),
              contains('certificates need an IP address'))));
      expect(project.leftovers, isEmpty);
    });

    test('an error of openssl stops the command and removes the lock',
        () async {
      await expectLater(
          project.createNodeCerts('web-2', '192.0.2.2', password: 'wrong'),
          _throwsText(startsWith('Exception: `openssl ca` failed (exit ')));
      expect(project.leftovers, isNot(contains('lockfile')));
    });

    // Last test of the group: it breaks the CA.
    test('an intermediate certificate that is not signed stops the command',
        () async {
      File(project.file('intermediate/certs/intermediate.cert.pem'))
          .deleteSync();
      File(project.file('intermediate/csr/intermediate.csr.pem')).deleteSync();
      // The root CA signs only for its own company.
      await expectLater(project.createCa(company: 'Other'),
          _throwsText(startsWith('Exception: `openssl ')));
    });
  }, skip: skip, timeout: timeout);

  test('a field with a control character is refused before a file is made',
      () async {
    final project = _Project('project', company: 'A\nB', batch: true);
    addTearDown(project.delete);
    await expectLater(project.createCa(),
        _throwsText(startsWith('Unsafe value for certificate company ')));
    expect(project.dir.listSync(), isEmpty);
  });
}
