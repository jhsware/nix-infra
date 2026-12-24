// What the certificates in the `ca` folder of a project say: subject, serial,
// end date and addresses. Nothing here contacts a node or needs a password.
import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/local_process.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;

/// The name of the type [cert] in the file names and in the subject.
String certTypeName(CertType cert) => cert == CertType.tls ? 'client' : 'peer';

/// The values of a certificate.
class CertificateInfo {
  const CertificateInfo({
    required this.subject,
    required this.serial,
    required this.notAfter,
    required this.addresses,
  });

  /// The fields of the subject, each as `<name>=<value>`: `CN=node001 peer tls`.
  final List<String> subject;

  /// The serial number, in hexadecimal characters.
  final String serial;

  /// The end date, in UTC.
  final DateTime notAfter;

  /// The IP addresses of the SAN. Empty for a CA.
  final List<InternetAddress> addresses;

  bool isExpiredAt(DateTime now) => !now.isBefore(notAfter);

  /// The whole days until [notAfter], 0 or less for an expired certificate.
  int daysLeftAt(DateTime now) => notAfter.difference(now).inDays;

  /// Whether [address] is an IP address of the SAN, in any notation.
  bool isFor(String address) =>
      addresses.contains(InternetAddress.tryParse(address));

  /// The end date without the time: `2032-01-01`.
  String get endDate => dateText(notAfter);

  /// The addresses without 127.0.0.1, which every node certificate has.
  String get addressText => addresses
      .where((address) => !address.isLoopback)
      .map((address) => address.address)
      .join(', ');
}

/// [time] as a date in UTC: `2032-01-01`.
String dateText(DateTime time) =>
    time.toUtc().toIso8601String().split('T').first;

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];
final _endDate = RegExp(
  r'^([A-Z][a-z]{2}) +(\d{1,2}) (\d{2}):(\d{2}):(\d{2}) (\d{4}) GMT$',
);

/// Reads the output of `openssl x509` with the options of [readCertificate].
///
/// Throws a [FormatException] when a value is missing or has another form.
CertificateInfo parseCertificate(String output) {
  final lines = const LineSplitter().convert(output);
  String valueOf(String label) => lines
      .firstWhere(
        (line) => line.startsWith(label),
        orElse: () => throw FormatException('no $label'),
      )
      .substring(label.length)
      .trim();

  final end = _endDate.firstMatch(valueOf('notAfter='));
  final month = end == null ? -1 : _months.indexOf(end[1]!);
  if (end == null || month < 0) {
    throw FormatException('the end date is "${valueOf('notAfter=')}"');
  }

  // The names are on the line after the heading.
  final san = lines.indexWhere(
    (line) => line.trim().startsWith('X509v3 Subject Alternative Name:'),
  );
  final names = san < 0 || san + 1 >= lines.length
      ? const <String>[]
      : lines[san + 1].split(',').map((name) => name.trim());
  const label = 'IP Address:';

  return CertificateInfo(
    subject: [
      for (final line
          in lines
              .skipWhile((line) => !line.startsWith('subject='))
              .skip(1)
              .takeWhile((line) => line.startsWith(' ')))
        line.trim(),
    ],
    serial: valueOf('serial='),
    notAfter: DateTime.utc(
      int.parse(end[6]!),
      month + 1,
      int.parse(end[2]!),
      int.parse(end[3]!),
      int.parse(end[4]!),
      int.parse(end[5]!),
    ),
    addresses: [
      for (final name in names)
        if (name.startsWith(label))
          // From the raw address: openssl writes IPv6 in its long form.
          InternetAddress.fromRawAddress(
            InternetAddress(name.substring(label.length)).rawAddress,
          ),
    ],
  );
}

/// Reads the certificate [file] with `openssl`.
///
/// Throws an [Exception] that names [file] when that fails.
Future<CertificateInfo> readCertificate(File file) async {
  // The SAN is read from -text: LibreSSL, the `openssl` of macOS, does not
  // know `-ext` in every version.
  final String output;
  try {
    output = await readLocal('openssl', [
      'x509', '-in', file.path, '-noout', //
      '-subject', '-nameopt', 'sep_multiline,sname,utf8',
      '-enddate', '-serial', '-text',
    ]);
    return parseCertificate(output);
  } on FormatException catch (e) {
    throw Exception(
      'The certificate ${file.path} cannot be read: ${e.message}',
    );
  } on ProcessException {
    rethrow; // openssl is missing.
  } on Exception catch (e) {
    throw Exception(
      'The certificate ${file.path} cannot be read: '
      '${'$e'.replaceFirst('Exception: ', '')}',
    );
  }
}

/// A certificate in the `ca` folder of a project.
class LocalCertificate {
  const LocalCertificate(this.name, this.type, this.info, {this.isNode = true});

  /// The name of the node, or of the CA.
  final String name;

  /// `client` or `peer` (see [certTypeName]), or `ca`.
  final String type;

  final CertificateInfo info;

  /// False for a CA.
  final bool isNode;
}

final _nodeCertificateFile = RegExp(r'^(.+)-(client|peer)-tls\.cert\.pem$');

/// The certificates that are in use in [workingDir]: the two of the CA, and
/// those of the nodes by name. [nodeNames], when given, leaves out the other
/// nodes; throws an [Exception] for a name without a certificate.
Future<List<LocalCertificate>> listCertificates(
  Directory workingDir, {
  Iterable<String>? nodeNames,
}) async {
  final caDir = '${workingDir.path}/ca';
  final privateDir = Directory('$caDir/intermediate/private');
  if (!privateDir.existsSync()) {
    throw Exception(
      'There is no certificate authority in $caDir. '
      '`nix-infra init` creates it.',
    );
  }

  final nodeFiles =
      [
        for (final file in privateDir.listSync().whereType<File>())
          if (_nodeCertificateFile.firstMatch(path.basename(file.path))
              case final match?)
            if (nodeNames == null || nodeNames.contains(match[1]))
              (name: match[1]!, type: match[2]!, file: file),
      ]..sort(
        (a, b) => a.name == b.name
            ? a.type.compareTo(b.type)
            : a.name.compareTo(b.name),
      );
  final missing = [
    for (final name in nodeNames ?? const <String>[])
      if (!nodeFiles.any((f) => f.name == name)) name,
  ];
  if (missing.isNotEmpty) {
    throw Exception(
      'No certificate in ${privateDir.path} for: '
      '${missing.join(', ')}. `cluster init-ctrl` and `cluster init-node` '
      'make the first ones.',
    );
  }

  return [
    for (final (name, file) in [
      ('root CA', File('$caDir/certs/ca.cert.pem')),
      (
        'intermediate CA',
        File('$caDir/intermediate/certs/intermediate.cert.pem'),
      ),
    ])
      if (file.existsSync())
        LocalCertificate(
          name,
          'ca',
          await readCertificate(file),
          isNode: false,
        ),
    for (final (:name, :type, :file) in nodeFiles)
      LocalCertificate(name, type, await readCertificate(file)),
  ];
}

/// From how many days before the end date a certificate expires soon.
const expiresSoonDays = 90;

/// What is wrong with [certificate] at the time [now]; empty when nothing is.
///
/// [addresses], when given, are the addresses of the nodes by name. Without
/// them the address is not checked.
List<String> certificateMarks(
  LocalCertificate certificate, {
  required DateTime now,
  Map<String, String>? addresses,
}) {
  final info = certificate.info;
  final address = addresses?[certificate.name];
  return [
    if (info.isExpiredAt(now))
      'expired'
    else if (info.daysLeftAt(now) <= expiresSoonDays)
      'expires soon',
    if (certificate.isNode && addresses != null)
      if (address == null)
        'no such node'
      else if (!info.isFor(address))
        'address differs (the node has $address)',
  ];
}
