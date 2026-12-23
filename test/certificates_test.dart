// createCertificateAuthority, generateCerts and renewCerts of
// lib/certificates.dart, and lib/certificate_info.dart, with the real
// `openssl`: the certificates for ordinary values, and for paths, names and
// fields with characters that a shell or OpenSSL reads.
//
// Skipped when `openssl` is missing.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/certificate_info.dart';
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
      createCerts({name: ip}, password: password);

  /// Makes the certificates of [nodes], the address of each by its name.
  Future<void> createCerts(Map<String, String> nodes,
          {String password = _intermediatePass}) =>
      generateCerts(
        dir,
        [
          for (final MapEntry(key: name, value: ip) in nodes.entries)
            ClusterNode(name, ip, 1, 'test-key'),
        ],
        [CertType.tls, CertType.peer],
        passwordIntermediateCa: password,
        certEmail: 'ops@example.com',
        certCountryCode: 'SE',
        certStateProvince: 'Stockholm',
        certCompany: company,
        batch: batch,
      );

  Future<List<RenewedCertificate>> renew(String name, String ip,
          {String password = _intermediatePass}) =>
      renewCerts(
        dir,
        ClusterNode(name, ip, 1, 'test-key'),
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

  /// The temporary files and folders of [generateCerts] and [renewCerts].
  List<String> get leftovers => [
        for (final entity in Directory(file('intermediate')).listSync(
            recursive: true))
          if (RegExp(r'(/lockfile|-tls\.csr\.pem|/openssl-[^/]*\.cnf|'
                  r'/\.issue-[^/]*)$')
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

  // The tests of this group build on each other: a CA takes long to make.
  group('renewal', () {
    late _Project project;

    String inUse(String name) => project.file('intermediate/private/$name');
    Future<CertificateInfo> infoOf(String name) =>
        readCertificate(File(inUse(name)));
    String mode(String path) => File(path).statSync().modeString();
    const clientCert = 'node001-client-tls.cert.pem';
    const clientKey = 'node001-client-tls.key.pem';

    /// Issues a certificate for node001 as nix-infra does, but with [options]
    /// for the end date, and puts it in the place of the client certificate.
    void replaceClientCert(List<String> options) {
      final config = File('${project.temp.path}/test.cnf')
        ..writeAsStringSync(File(project.file('intermediate/openssl.cnf'))
            .readAsStringSync()
            .replaceAll(
                '[%%SUBJ_ALT_NAME%%]', 'IP:192.0.2.10, IP:127.0.0.1'));
      final request = '${project.temp.path}/test.csr';
      _openssl([
        'req', '-config', config.path, '-key', inUse(clientKey), '-new', //
        '-subj', '/CN=node001 client tls', '-out', request, '-batch',
      ]);
      File(inUse(clientCert)).deleteSync();
      _openssl([
        'ca', '-config', config.path, '-extensions', 'client_tls', //
        ...options, '-notext', '-in', request, '-out', inUse(clientCert),
        '-passin', 'pass:$_intermediatePass', '-batch',
      ]);
    }

    setUpAll(() async {
      project = _Project("a project's folder", company: 'Example', batch: true);
      await project.createCa();
      await project.createNodeCerts('node001', '192.0.2.10');
    });
    tearDownAll(() => project.delete());
    tearDown(() => expect(project.leftovers, isEmpty));

    test('new keys and certificates, also in a CA folder that refuses a '
        'second certificate with the same subject', () async {
      // What the first `openssl ca` wrote, as in every existing project.
      final attributes = File(project.file('intermediate/index.txt.attr'));
      expect(attributes.readAsStringSync(), contains('unique_subject = yes'));
      final oldKey = File(inUse(clientKey)).readAsStringSync();
      final oldCert = File(inUse(clientCert)).readAsStringSync();
      final old = await infoOf(clientCert);

      final renewed = await project.renew('node001', '192.0.2.10');
      expect(renewed.map((c) => c.type), [CertType.tls, CertType.peer]);
      expect(renewed.first.replaced.serial, old.serial);
      expect(renewed.first.info.serial, isNot(old.serial));
      expect((await infoOf(clientCert)).serial, renewed.first.info.serial);
      expect(renewed.first.files.map((f) => path.basename(f.path)),
          [clientKey, clientCert]);

      project.expectCertificates('node001');
      expect(
          _extensionsOf(inUse(clientCert)), _clientExtensions('192.0.2.10'));
      expect(File(inUse(clientKey)).readAsStringSync(), isNot(oldKey));
      expect(mode(inUse(clientKey)), 'r--------');
      expect(mode(inUse(clientCert)), 'r--r--r--');

      final replacedDir = renewed.first.replacedDir.path;
      expect(
          replacedDir,
          matches('/ca/intermediate/private/replaced/'
              '\\d{4}-\\d{2}-\\d{2}-${old.serial}\$'));
      expect(File('$replacedDir/$clientKey').readAsStringSync(), oldKey);
      expect(File('$replacedDir/$clientCert').readAsStringSync(), oldCert);
      expect(mode('$replacedDir/$clientKey'), 'r--------');
      expect(mode('$replacedDir/$clientCert'), 'r--r--r--');

      // Both stay in the list of the CA: a revocation needs the old one.
      final index =
          File(project.file('intermediate/index.txt')).readAsLinesSync();
      expect(index.where((l) => l.contains('CN=node001 client tls')),
          hasLength(2));
      expect(attributes.readAsStringSync(), 'unique_subject = no\n');
    });

    test('a signature that fails leaves the files in use as they are',
        () async {
      final before = {
        for (final name in [clientKey, clientCert])
          name: File(inUse(name)).readAsStringSync(),
      };
      await expectLater(
          project.renew('node001', '192.0.2.10', password: 'wrong'),
          _throwsText(startsWith('Exception: `openssl ca` failed (exit ')));
      for (final MapEntry(key: name, value: text) in before.entries) {
        expect(File(inUse(name)).readAsStringSync(), text);
      }
    });

    test('putBackCerts undoes a renewal', () async {
      final before = File(inUse(clientCert)).readAsStringSync();
      final renewed = await project.renew('node001', '192.0.2.10');
      final unused = File(inUse(clientCert)).readAsStringSync();
      putBackCerts(renewed);
      expect(File(inUse(clientCert)).readAsStringSync(), before);
      expect(renewed.first.replacedDir.existsSync(), isFalse);
      project.expectCertificates('node001');

      final kept = Directory(inUse('replaced'))
          .listSync()
          .where((d) => d.path.endsWith('-${renewed.first.info.serial}'))
          .single;
      expect(File('${kept.path}/$clientCert').readAsStringSync(), unused);
    });

    test('a node without certificates cannot be renewed', () {
      expect(project.renew('node002', '192.0.2.11'),
          _throwsText(contains('node002-client-tls.cert.pem cannot be read')));
    });

    test('generateCerts uses valid certificates again', () async {
      final before = File(inUse(clientCert)).readAsStringSync();
      await project.createNodeCerts('node001', '192.0.2.10');
      expect(File(inUse(clientCert)).readAsStringSync(), before);
    });

    test('generateCerts refuses certificates for another address', () async {
      await expectLater(
          project.createCerts({
            'node001': '192.0.2.99',
            'node003': '192.0.2.12',
          }),
          _throwsText(allOf(
              contains('The client certificate of node001 is for the address '
                  '192.0.2.10, but the node has 192.0.2.99.'),
              contains('The peer certificate of node001'),
              contains('cluster certs renew --issue-only '
                  '--target="node001"'))));
      expect(File(inUse('node003-client-tls.key.pem')).existsSync(), isFalse);

      // The renewal uses the new address.
      await project.renew('node001', '192.0.2.99');
      expect((await infoOf(clientCert)).addressText, '192.0.2.99');
      await project.createNodeCerts('node001', '192.0.2.99');
      await project.renew('node001', '192.0.2.10');
    });

    test('an expired certificate: refused by generateCerts, listed, renewed',
        () async {
      replaceClientCert([
        '-startdate', '20200101000000Z', '-enddate', '20210203040506Z', //
      ]);
      expect((await infoOf(clientCert)).notAfter,
          DateTime.utc(2021, 2, 3, 4, 5, 6));
      await expectLater(
          project.createNodeCerts('node001', '192.0.2.10'),
          _throwsText(
              contains('certificate of node001 expired on 2021-02-03.')));

      final listed = await listCertificates(project.dir);
      final now = DateTime.now();
      expect([
        for (final c in listed)
          (c.name, c.type, certificateMarks(c, now: now).join()),
      ], [
        ('root CA', 'ca', ''),
        ('intermediate CA', 'ca', ''),
        ('node001', 'client', 'expired'),
        ('node001', 'peer', ''),
      ]);

      await project.renew('node001', '192.0.2.10');
      expect((await infoOf(clientCert)).isExpiredAt(now), isFalse);
    });

    test('the marks of a certificate', () async {
      final certificate = (await listCertificates(project.dir,
              nodeNames: ['node001']))
          .firstWhere((c) => c.isNode);
      List<String> marks(int daysBefore, [Map<String, String>? addresses]) =>
          certificateMarks(certificate,
              now: certificate.info.notAfter
                  .subtract(Duration(days: daysBefore)),
              addresses: addresses);
      expect(marks(91), isEmpty);
      expect(marks(90), ['expires soon']);
      expect(marks(0), ['expired']);
      expect(marks(91, {'node001': '192.0.2.10'}), isEmpty);
      expect(marks(90, {'node001': '192.0.2.99'}),
          ['expires soon', 'address differs (the node has 192.0.2.99)']);
      expect(marks(91, {}), ['no such node']);

      await expectLater(
          listCertificates(project.dir, nodeNames: ['node001', 'node009']),
          _throwsText(contains(' for: node009. ')));
    });

    // Last test of the group: it replaces the intermediate CA certificate.
    test('a certificate does not outlast the intermediate CA', () async {
      final caCert =
          File(project.file('intermediate/certs/intermediate.cert.pem'))
            ..deleteSync();
      File(project.file('intermediate/certs/ca-chain.cert.pem')).deleteSync();
      File(project.file('index.txt.attr'))
          .writeAsStringSync('unique_subject = no\n');
      _openssl([
        'ca', '-config', project.file('openssl.cnf'), //
        '-extensions', 'v3_intermediate_ca', '-days', '100', '-notext',
        '-in', project.file('intermediate/csr/intermediate.csr.pem'),
        '-out', caCert.path, '-passin', 'pass:$_caPass', '-batch',
      ]);
      await project.renew('node001', '192.0.2.10');
      expect((await infoOf(clientCert)).notAfter,
          (await readCertificate(caCert)).notAfter);
    });
  }, skip: skip, timeout: timeout);

  test('parseCertificate reads the output of LibreSSL', () {
    final info = parseCertificate('''
subject=
    C=SE
    CN=node001 client tls
notAfter=Jan  1 15:12:32 2032 GMT
serial=100A
Certificate:
    Data:
        X509v3 extensions:
            X509v3 Subject Alternative Name: 
                IP Address:2001:DB8:0:0:0:0:0:1, IP Address:127.0.0.1
''');
    expect(info.subject, ['C=SE', 'CN=node001 client tls']);
    expect(info.serial, '100A');
    expect(info.notAfter, DateTime.utc(2032, 1, 1, 15, 12, 32));
    expect(info.isFor('2001:db8::1'), isTrue);
    expect(info.isFor('2001:db8::2'), isFalse);
    expect(info.isFor('node001.example.com'), isFalse);
    expect(info.addressText, '2001:db8::1');
    expect(() => parseCertificate('serial=1'), throwsFormatException);
  });

  test('a field with a control character is refused before a file is made',
      () async {
    final project = _Project('project', company: 'A\nB', batch: true);
    addTearDown(project.delete);
    await expectLater(project.createCa(),
        _throwsText(startsWith('Unsafe value for certificate company ')));
    expect(project.dir.listSync(), isEmpty);
  });
}
