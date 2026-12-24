// `cluster certs`: the deployment of renewed certificates of
// lib/certificate_renewal.dart, and the commands of bin/commands/certs.dart.
//
// The certificates are real. A node is a folder on this computer: its scripts
// run in `sh`, with stubs for systemctl, etcdctl and nixos-rebuild.
//
// Skipped when `openssl` is missing.
@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:nix_infra/certificate_info.dart';
import 'package:nix_infra/certificate_renewal.dart';
import 'package:nix_infra/certificates.dart';
import 'package:nix_infra/nixos_upgrade.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'support/cli_process.dart';

const _pass = 'intermediate-pass-1';
const _fields = (
  email: 'ops@example.com',
  country: 'SE',
  state: 'Stockholm',
  company: 'Example',
);

bool _hasOpenssl() {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// The stubs read what they answer from files in `$NODE`, and append their
/// command line to `$NODE/log`.
const _stubs = {
  // The first of the units in `units` is loaded, and so on.
  'systemctl': r'''
#!/bin/sh
case "$*" in
  "show -p LoadState --value "*)
    unit=${5%.service}
    if grep -qx "$unit" "$NODE/units"; then echo loaded; else echo not-found; fi ;;
  "show -p Environment "*)
    unit=${6%.service}
    cat "$NODE/environment-$unit" 2>/dev/null ;;
  "is-active "*)
    unit=${2%.service}
    cat "$NODE/state-$unit" 2>/dev/null || echo active ;;
  *)
    echo "systemctl $*" >> "$NODE/log"
    [ ! -e "$NODE/restart-fails" ] || { echo "Job failed"; exit 1; } ;;
esac
''',
  // With `only-old`, etcd accepts only the certificate that is in that file.
  'etcdctl': r'''
#!/bin/sh
echo "etcdctl $*" >> "$NODE/log"
if [ -e "$NODE/only-old" ]; then
  for cert in "$NODE"/certs/*-client-tls.cert.pem; do
    cmp -s "$cert" "$NODE/only-old" || { echo "unhealthy cluster"; exit 1; }
  done
fi
echo "is healthy"
''',
  // Copies the certificates to the store, as Nix does for a path literal.
  'nixos-rebuild': r'''
#!/bin/sh
echo "nixos-rebuild $*" >> "$NODE/log"
[ ! -e "$NODE/rebuild-fails" ] || { echo "error: evaluation"; exit 1; }
generation=$(grep -c nixos-rebuild "$NODE/log")
mkdir -p "$NODE/nix/store"
line=Environment=PATH=/nix/store/abc-path/bin
for file in "$NODE"/certs/*-tls.*.pem; do
  copy="$NODE/nix/store/hash$generation-${file##*/}"
  cp "$file" "$copy"
  line="$line ETCD_FILE=$copy"
done
echo "$line" > "$NODE/environment-etcd"
''',
};

/// A node with the certificates of the project in `certs`.
class _LocalNode implements NodeAccess {
  _LocalNode(this.dir, {required String units}) {
    File('$dir/units')
      ..createSync(recursive: true)
      ..writeAsStringSync(units.split(' ').join('\n'));
    for (final MapEntry(key: name, value: text) in _stubs.entries) {
      File('$dir/bin/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync(text);
    }
    Process.runSync('chmod', ['-R', '755', '$dir/bin']);
    Directory('$dir/certs').createSync();
  }

  final String dir;

  /// Whether the connection is lost before a command runs.
  bool Function(String command) losesConnection = (_) => false;

  @override
  Future<SshCommandResult> run(
    String command, {
    bool waitForSsh = false,
  }) async {
    if (losesConnection(command)) throw Exception('connection lost');
    final result = await Process.run(
      'sh',
      ['-c', command],
      environment: {
        'NODE': dir,
        'PATH': '$dir/bin:${Platform.environment['PATH']}',
      },
    );
    return SshCommandResult(
      '${result.stdout}${result.stderr}',
      result.exitCode,
    );
  }

  @override
  Future<Map<String, String?>> readFiles(Iterable<String> paths) =>
      throw UnimplementedError();

  @override
  Future<void> writeFiles(Map<String, String> files) async {
    for (final MapEntry(key: path, value: text) in files.entries) {
      // Made before, readable for its owner only.
      expect(File(path).statSync().modeString(), 'rw-------');
      File(path).writeAsStringSync(text);
    }
  }

  void set(String name, [String text = '']) =>
      File('$dir/$name').writeAsStringSync(text);

  /// The commands that changed something, or asked etcd.
  List<String> get log => File('$dir/log').existsSync()
      ? File('$dir/log').readAsLinesSync()
      : const [];

  Map<String, String> get certs => {
    for (final file in Directory('$dir/certs').listSync().cast<File>())
      path.basename(file.path): file.readAsStringSync(),
  };
}

void main() {
  final skip = _hasOpenssl() ? false : 'openssl not found';
  const timeout = Timeout(Duration(minutes: 5));

  final ctrl = ClusterNode('etcd001', '192.0.2.1', 1, 'test-key');
  final worker = ClusterNode('web001', '192.0.2.2', 2, 'test-key');

  group(
    'cluster certs',
    () {
      late Directory temp;
      late Directory project;

      String inUse(String name) =>
          '${project.path}/ca/intermediate/private/$name';

      /// The files of [node] in the project that are in use.
      Map<String, String> localCerts(ClusterNode node) => {
        for (final file in Directory(inUse('')).listSync().whereType<File>())
          if (path.basename(file.path).startsWith('${node.name}-'))
            path.basename(file.path): file.readAsStringSync(),
      };

      Future<List<RenewedCertificate>> issue(
        ClusterNode node, {
        String password = _pass,
      }) => renewCerts(
        project,
        node,
        [CertType.tls, if (node == ctrl) CertType.peer],
        passwordIntermediateCa: password,
        certEmail: _fields.email,
        certCountryCode: _fields.country,
        certStateProvince: _fields.state,
        certCompany: _fields.company,
        batch: true,
      );

      setUpAll(() async {
        temp = Directory.systemTemp.createTempSync('nix_infra_renewal_');
        project = Directory('${temp.path}/project')..createSync();
        await createCertificateAuthority(
          project,
          'ca-pass',
          _pass,
          certEmail: _fields.email,
          certCountryCode: _fields.country,
          certStateProvince: _fields.state,
          certCompany: _fields.company,
          batch: true,
        );
        for (final (node, certs) in [
          (ctrl, [CertType.tls, CertType.peer]),
          (worker, [CertType.tls]),
        ]) {
          await generateCerts(
            project,
            [node],
            certs,
            passwordIntermediateCa: _pass,
            certEmail: _fields.email,
            certCountryCode: _fields.country,
            certStateProvince: _fields.state,
            certCompany: _fields.company,
            batch: true,
          );
        }
        File('${project.path}/servers.yaml').writeAsStringSync('''
servers:
  etcd001:
    ip: 192.0.2.1
    ssh_key: ./ssh/missing
  web001:
    ip: 192.0.2.2
    ssh_key: ./ssh/missing
''');
        File('${project.path}/.env').writeAsStringSync('''
SSH_KEY=test-key
INTERMEDIATE_CA_PASS=$_pass
CERT_EMAIL=${_fields.email}
''');
      });
      tearDownAll(() => temp.deleteSync(recursive: true));

      group('the deployment', () {
        late _LocalNode ctrlAccess;
        late _LocalNode workerAccess;
        late Map<ClusterNode, Map<String, String>> before;
        var count = 0;

        _LocalNode nodeWithCerts(ClusterNode node, String units) {
          final access = _LocalNode(
            '${temp.path}/node${++count}',
            units: units,
          );
          localCerts(node).forEach((name, text) {
            File('${access.dir}/certs/$name').writeAsStringSync(text);
          });
          return access;
        }

        setUp(() async {
          ctrlAccess = nodeWithCerts(ctrl, 'etcd');
          workerAccess = nodeWithCerts(worker, 'flannel confd');
          before = {
            for (final node in [ctrl, worker]) node: localCerts(node),
          };
        });

        /// Renews [node]. [certsDir] is that of its [_LocalNode].
        Future<List<RenewedCertificate>> renew(
          ClusterNode node, {
          String password = _pass,
        }) =>
            CertificateDeployment(
              accessTo: (n) => n == ctrl ? ctrlAccess : workerAccess,
              ctrlNode: ctrl,
              certsDir:
                  '${(node == ctrl ? ctrlAccess : workerAccess).dir}/certs',
              timeout: const Duration(milliseconds: 100),
              interval: const Duration(milliseconds: 10),
            ).renewNode(
              node,
              () => issue(node, password: password),
              isCtrlNode: node == ctrl,
            );

        Matcher fails({Object? step, Object? reason, Object? state}) => throwsA(
          isA<CertificateRenewalException>()
              .having((e) => e.step, 'step', step ?? anything)
              .having((e) => e.reason, 'reason', reason ?? anything)
              .having((e) => e.state, 'state', state ?? anything),
        );

        /// The files of before are in use on [access] and in the project.
        void expectUnchanged(ClusterNode node, _LocalNode access) {
          expect(access.certs, before[node]);
          expect(localCerts(node), before[node]);
        }

        test('a worker: the new files, a restart, and nothing left', () async {
          final renewed = await renew(worker);
          expect(renewed.map((c) => c.type), [CertType.tls]);
          expect(workerAccess.certs, localCerts(worker));
          expect(workerAccess.certs, isNot(before[worker]));
          expect(
            File(
              '${workerAccess.dir}/certs/web001-client-tls.key.pem',
            ).statSync().modeString(),
            'r--------',
          );
          expect(workerAccess.log, [
            'systemctl restart flannel.service confd.service',
          ]);
          // Before, and two times after.
          const health =
              'etcdctl --endpoints=https://192.0.2.1:2379 endpoint '
              'health --cluster';
          expect(ctrlAccess.log, [health, health, health]);
        });

        test('a control node that reads the files: a restart', () async {
          await renew(ctrl);
          expect(ctrlAccess.certs, localCerts(ctrl));
          expect(ctrlAccess.certs, hasLength(4));
          expect(ctrlAccess.log, contains('systemctl restart etcd.service'));
          expect(ctrlAccess.log.join(), isNot(contains('nixos-rebuild')));
        });

        test(
          'a control node with copies in the Nix store: a rebuild',
          () async {
            await ctrlAccess.run('nixos-rebuild first');
            await renew(ctrl);
            expect(ctrlAccess.certs, localCerts(ctrl));
            expect(
              ctrlAccess.log,
              contains('nixos-rebuild switch --fast --impure'),
            );
            expect(ctrlAccess.log.join(), isNot(contains('systemctl restart')));
            final units = parseCertificateUnits(
              (await ctrlAccess.run(
                certificateUnitsScript('${ctrlAccess.dir}/certs'),
              )).output,
            );
            expect(units, [
              (
                name: 'etcd',
                source: CertificateSource.storeCopy,
                state: 'active',
              ),
            ]);
          },
        );

        test('etcd is not healthy: nothing is issued', () async {
          ctrlAccess.set('only-old', 'other');
          for (final node in [ctrl, worker]) {
            await expectLater(
              renew(node),
              fails(
                step: 'the check before the renewal',
                reason: allOf(
                  contains(
                    'etcd is not healthy, asked on '
                    'etcd001 (exit 1)',
                  ),
                  contains('unhealthy cluster'),
                ),
                state: 'Nothing was changed on the node.',
              ),
            );
          }
          expectUnchanged(ctrl, ctrlAccess);
          expectUnchanged(worker, workerAccess);
          expect(workerAccess.log, isEmpty);
        });

        test(
          'a service that is not active, and a node without services',
          () async {
            workerAccess.set('state-confd', 'failed');
            await expectLater(renew(worker), fails(reason: 'confd is failed'));
            workerAccess.set('units', 'other');
            await expectLater(
              renew(worker),
              fails(reason: contains('Use --issue-only')),
            );
            expectUnchanged(worker, workerAccess);
          },
        );

        test('a wrong password changes nothing', () async {
          await expectLater(
            renew(worker, password: 'wrong'),
            fails(
              step: 'issuing the certificates',
              reason: startsWith('`openssl ca` failed'),
              state: 'Nothing was changed on the node.',
            ),
          );
          expectUnchanged(worker, workerAccess);
        });

        test(
          'the node is not healthy afterwards: the old files are back',
          () async {
            ctrlAccess.set(
              'only-old',
              ctrlAccess.certs['etcd001-client-tls.cert.pem']!,
            );
            await expectLater(
              renew(ctrl),
              fails(
                step: 'the check after the renewal',
                reason: contains('etcd is not healthy'),
                state:
                    'The old certificates are back, and the node is '
                    'healthy with them.',
              ),
            );
            expectUnchanged(ctrl, ctrlAccess);
            expect(
              ctrlAccess.log.where(
                (l) => l == 'systemctl restart etcd.service',
              ),
              hasLength(2),
            );
          },
        );

        test('the same with copies in the Nix store: rebuilt again', () async {
          await ctrlAccess.run('nixos-rebuild first');
          ctrlAccess.set(
            'only-old',
            ctrlAccess.certs['etcd001-client-tls.cert.pem']!,
          );
          await expectLater(
            renew(ctrl),
            fails(state: startsWith('The old certificates are back, and')),
          );
          expectUnchanged(ctrl, ctrlAccess);
          expect(
            ctrlAccess.log.where((l) => l.startsWith('nixos-rebuild sw')),
            hasLength(2),
          );
        });

        test('a rebuild that fails does not change what etcd uses', () async {
          await ctrlAccess.run('nixos-rebuild first');
          ctrlAccess.set('rebuild-fails');
          await expectLater(
            renew(ctrl),
            fails(
              step: 'restarting the services',
              reason: 'nixos-rebuild failed (exit 1)',
              state: startsWith('The old certificates are back, and'),
            ),
          );
          expectUnchanged(ctrl, ctrlAccess);
        });

        test(
          'a restart that also fails with the old files is reported',
          () async {
            workerAccess.set('restart-fails');
            await expectLater(
              renew(worker),
              fails(
                reason: contains('Job failed'),
                state: allOf(
                  startsWith(
                    'WARNING! The old certificates are '
                    'back in ',
                  ),
                  contains('the node is not healthy'),
                ),
              ),
            );
            expectUnchanged(worker, workerAccess);
          },
        );

        test('the connection is lost for good: the text says where the old '
            'files are', () async {
          var lost = false;
          workerAccess.losesConnection = (command) =>
              lost = lost || command.contains("'restart'");
          await expectLater(
            renew(worker),
            fails(
              reason: contains('connection lost'),
              state: allOf(
                startsWith('WARNING! It is not known which'),
                contains('.previous on the node'),
                contains('/private/replaced/'),
              ),
            ),
          );
          // The node has the new files, and so has the project.
          expect(localCerts(worker), isNot(before[worker]));
          expect(
            workerAccess.certs['web001-client-tls.key.pem'],
            localCerts(worker)['web001-client-tls.key.pem'],
          );
          expect(
            workerAccess.certs['web001-client-tls.key.pem.previous'],
            before[worker]!['web001-client-tls.key.pem'],
          );
        });

        test('the connection is lost before the files are replaced', () async {
          workerAccess.set('certs/web001-client-tls.key.pem.previous', 'stale');
          var calls = 0;
          workerAccess.losesConnection = (command) =>
              command.contains('umask 077') && calls++ == 0;
          await expectLater(
            renew(worker),
            fails(
              step: 'copying the certificates',
              state: 'The node uses its old certificates.',
            ),
          );
          expectUnchanged(worker, workerAccess);
        });

        test('files of a run that was killed are not put back', () async {
          workerAccess.set('certs/web001-client-tls.key.pem.previous', 'stale');
          await renew(worker);
          expect(workerAccess.certs, localCerts(worker));
        });

        test(
          'renewNodes stops at the first failure and says what is done',
          () async {
            final third = ClusterNode('web002', '192.0.2.3', 3, 'test-key');
            final printed = <String>[];
            final succeeded = await runZoned(
              () => renewNodes([ctrl, worker, third], (node) {
                if (node == ctrl) return issue(node);
                throw const CertificateRenewalException(
                  'the step',
                  'the reason',
                  'the state',
                );
              }),
              zoneSpecification: ZoneSpecification(
                print: (_, _, _, line) => printed.add(line),
              ),
            );
            expect(succeeded, isFalse);
            final output = printed.join('\n');
            expect(output, contains('Renewed: etcd001\n'));
            expect(output, contains('Failed: web001\n'));
            expect(output, contains('Not started: web002\n'));
            expect(output, contains('the step: the reason\n- the state'));
            expect(output, contains('not revoked'));
            expect(output, matches('etcd001 peer, serial [0-9A-F]+: until 20'));
          },
        );
      });

      group('the command line', () {
        List<String> certs(List<String> args) => [
          'cluster',
          '-d',
          project.path,
          'certs',
          ...args,
        ];

        test('list: every certificate, exit code 0', () async {
          final (exitCode, output) = await runCliFromPipe(certs(['list']));
          for (final row in [
            r'root CA +ca +- +20\d\d-\d\d-\d\d +\d+$',
            r'intermediate CA +ca +- +20',
            r'etcd001 +client +192\.0\.2\.1 +20\d\d-\d\d-\d\d +183\d$',
            r'etcd001 +peer +192\.0\.2\.1 ',
            r'web001 +client +192\.0\.2\.2 ',
          ]) {
            expect(output, matches(RegExp('^- $row', multiLine: true)));
          }
          expect(output, isNot(contains('WARNING')));
          expect(exitCode, 0);

          final (_, one) = await runCliFromPipe(
            certs(['list', '--target=web001']),
          );
          expect(one, isNot(contains('etcd001')));
        });

        test('list without a provider leaves the address check out', () async {
          final other = Directory('${temp.path}/no-provider')..createSync();
          Process.runSync('cp', ['-R', '${project.path}/ca', other.path]);
          final (exitCode, output) = await runCliFromPipe([
            'cluster',
            '-d',
            other.path,
            'certs',
            'list',
          ]);
          expect(output, contains('WARNING! The addresses were not compared'));
          expect(output, contains('web001'));
          expect(exitCode, 0);
        });

        test('renew asks, and names what it replaces', () async {
          final before = localCerts(ctrl);
          final (exitCode, output) = await runCliFromPipe(
            certs(['renew', '--ctrl-nodes=etcd001', '--target=web001 etcd001']),
            input: 'y\n',
          );
          expect(output, contains('Pass --batch'));
          expect(
            output,
            matches(
              RegExp(
                r'etcd001 \(192\.0\.2\.1, Self-Hosting\): client until '
                r'20\S+, peer until 20\S+: restarts etcd.*'
                r'web001 \(192\.0\.2\.2, Self-Hosting\): client until 20\S+: '
                r'restarts flannel and confd',
                dotAll: true,
              ),
            ),
          );
          expect(exitCode, 1);
          expect(localCerts(ctrl), before);
        });

        test('renew for a worker needs a control node', () async {
          final (exitCode, output) = await runCliFromPipe(
            certs(['renew', '--target=web001']),
          );
          expect(output, contains('No names in --ctrl-nodes (or CTRL_NODES)'));
          expect(exitCode, 1);
        });

        test(
          'renew --batch: a node that does not answer keeps everything',
          () async {
            final before = localCerts(ctrl);
            final (exitCode, output) = await runCliFromPipe(
              certs(['renew', '--batch', '--target=etcd001']),
            );
            expect(output, contains('the check before the renewal: '));
            expect(output, contains('Renewed: none'));
            expect(output, contains('Failed: etcd001'));
            expect(exitCode, 1);
            expect(localCerts(ctrl), before);
          },
          timeout: timeout,
        );

        test('renew --issue-only does not connect', () async {
          final before = localCerts(worker);
          final (exitCode, output) = await runCliFromPipe(
            certs(['renew', '--issue-only', '--batch', '--target=web001']),
          );
          expect(output, contains('Renewed: web001'));
          expect(output, contains('not revoked'));
          expect(output, contains('`cluster init-node`'));
          expect(exitCode, 0);
          expect(localCerts(worker), isNot(before));
        });
      }, timeout: timeout);

      // Last: it breaks the certificate of the worker.
      test('list exits with code 1 when a certificate is expired', () async {
        final info = await readCertificate(
          File(inUse('web001-client-tls.cert.pem')),
        );
        expect(info.isExpiredAt(DateTime.now()), isFalse);
        final key = '${temp.path}/expired.key';
        final cert = '${temp.path}/expired.pem';
        final made = Process.runSync('openssl', [
          'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', key, //
          '-out', cert, '-subj', '/CN=web001 client tls',
          '-not_before', '20200101000000Z', '-not_after', '20210101000000Z',
        ]);
        if (made.exitCode != 0) {
          return markTestSkipped('openssl req has no -not_after');
        }
        File(inUse('web001-client-tls.cert.pem')).deleteSync();
        File(cert).copySync(inUse('web001-client-tls.cert.pem'));
        final (exitCode, output) = await runCliFromPipe([
          'cluster',
          '-d',
          project.path,
          'certs',
          'list',
        ]);
        expect(
          output,
          matches(r'web001 +client +- +2021-01-01 +-\d+ +expired'),
        );
        expect(exitCode, 1);
      });
    },
    skip: skip,
    timeout: timeout,
  );
}
