// The deployment of renewed certificates (`cluster certs renew`): one node at
// a time, checked before and after, and undone when the check fails. See
// docs/CLUSTER.md "Certificates".
import 'package:nix_infra/certificate_info.dart';
import 'package:nix_infra/certificates.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/etcd_command.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/nixos_upgrade.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;

/// The systemd units that keep the certificates open or read them at their
/// start. A control node runs etcd, the other nodes flannel and confd.
const certificateUnits = ['etcd', 'flannel', 'confd'];

/// Where a unit reads the certificates.
enum CertificateSource {
  /// The files in `/root/certs`: a restart is enough.
  files,

  /// Copies in the Nix store that are the same as the files. Nix makes them
  /// when a configuration names a file as a path without quotes, as the
  /// template of the control node does. Only a rebuild makes new ones.
  storeCopy,

  /// Copies in the Nix store that differ from the files.
  oldStoreCopy,
}

/// A systemd unit of [certificateUnits] on a node.
typedef CertificateUnit = ({
  String name,
  CertificateSource source,
  String state,
});

/// The script that prints the units of [certificateUnits] that a node has,
/// for [parseCertificateUnits]. It changes nothing.
String certificateUnitsScript(String certsDir) =>
    '''
for unit in ${certificateUnits.join(' ')}; do
  [ "\$(systemctl show -p LoadState --value "\$unit.service")" = loaded ] || continue
  source=files
  for file in \$(systemctl show -p Environment -p ExecStart "\$unit.service" |
      grep -o '/[^ ="]*nix/store/[^ ="]*-tls\\.[a-z]*\\.pem' | sort -u); do
    name=\${file##*/}
    [ "\$source" = oldStoreCopy ] || source=storeCopy
    cmp -s "\$file" ${shellQuote(certsDir)}/"\${name#*-}" || source=oldStoreCopy
  done
  echo "unit: \$unit \$source \$(systemctl is-active "\$unit.service")"
done
''';

final _unitLine = RegExp(r'^unit: (\S+) (\S+) (\S*)$', multiLine: true);

List<CertificateUnit> parseCertificateUnits(String output) => [
  for (final match in _unitLine.allMatches(output))
    (
      name: match[1]!,
      source: CertificateSource.values.byName(match[2]!),
      state: match[3]!,
    ),
];

/// The commands that replace the files [names] in [certsDir] on a node.
///
/// `<name>.new` is made first, readable for root only, and gets its content
/// over SFTP. `<name>.previous` is the file of before, until the new one was
/// checked.
class CertificateFileScripts {
  CertificateFileScripts(this.certsDir, List<String> names)
    : _files = [
        for (final name in names) '$certsDir/${checkPathSegment(name, 'file')}',
      ];

  final String certsDir;
  final List<String> _files;

  static String _script(Iterable<List<String>> commands) => [
    'set -e',
    for (final command in commands) shellCommand(command),
  ].join('\n');

  /// Makes the empty `.new` files. A `.previous` that a run left which was
  /// killed is removed: the files in place now are the ones to go back to.
  String get prepare =>
      '''
set -e
umask 077
$cleanUp
${shellCommand(['touch', for (final file in _files) '$file.new'])}''';

  /// Puts the `.new` files in place. Fails before it changes a file when one
  /// of them is not there yet.
  String get replace => _script([
    ['chmod', '400', for (final file in _files) '$file.new'],
    // A second name for the same file, so it is never incomplete.
    for (final file in _files) ['ln', '-f', file, '$file.previous'],
    for (final file in _files) ['mv', '-f', '$file.new', file],
  ]);

  /// Undoes [replace], also when it stopped halfway.
  String get putBack =>
      '''
set -e
for file in ${shellCommand(_files)}; do
  if [ -e "\$file.previous" ]; then
    mv -f "\$file.previous" "\$file"
    rm -f "\$file.previous"
  fi
  rm -f "\$file.new"
done''';

  /// Removes what [prepare] and [replace] leave.
  String get cleanUp => shellCommand([
    'rm', '-f', //
    for (final file in _files) ...['$file.new', '$file.previous'],
  ]);
}

/// Why the certificates of a node were not renewed.
class CertificateRenewalException implements Exception {
  const CertificateRenewalException(this.step, this.reason, this.state);

  /// What failed.
  final String step;
  final String reason;

  /// Which certificates the node uses now.
  final String state;

  @override
  String toString() => '$step: $reason\n$state';
}

/// Replaces the certificates of nodes of a cluster.
class CertificateDeployment {
  /// [accessTo] gives the connection to a node ([SshNodeAccess]).
  ///
  /// [ctrlNode] is the control node that is asked for the health of etcd when
  /// another node is renewed. A control node is asked itself.
  ///
  /// [certsDir], [timeout] and [interval] are seams for the tests.
  CertificateDeployment({
    required this.accessTo,
    this.ctrlNode,
    this.certsDir = '/root/certs',
    this.timeout = const Duration(minutes: 3),
    this.interval = const Duration(seconds: 5),
  });

  final NodeAccess Function(ClusterNode node) accessTo;
  final ClusterNode? ctrlNode;
  final String certsDir;

  /// How long a node may take until it is healthy after a change.
  final Duration timeout;
  final Duration interval;

  /// Renews the certificates of [node]. [isCtrlNode] says that it runs etcd.
  /// [issue] makes the new certificates in the project ([renewCerts]).
  ///
  /// Nothing is issued when the services of [node] or etcd are not healthy
  /// before. When a later step fails, the old certificates are put back on
  /// the node and in the project. Throws a [CertificateRenewalException].
  Future<List<RenewedCertificate>> renewNode(
    ClusterNode node,
    Future<List<RenewedCertificate>> Function() issue, {
    required bool isCtrlNode,
  }) async {
    const unchanged = 'Nothing was changed on the node.';
    final before = await _reasonOf(() => _problemOf(node, isCtrlNode));
    if (before != null) {
      throw CertificateRenewalException(
        'the check before the renewal',
        before,
        unchanged,
      );
    }

    final List<RenewedCertificate> renewed;
    try {
      renewed = await issue();
    } catch (error) {
      throw CertificateRenewalException(
        'issuing the certificates',
        _text(error),
        unchanged,
      );
    }

    final files = [for (final certificate in renewed) ...certificate.files];
    final scripts = CertificateFileScripts(certsDir, [
      for (final file in files) path.basename(file.path),
    ]);
    final access = accessTo(node);
    var step = 'copying the certificates';
    var replaced = false;
    try {
      await _runStep(access, scripts.prepare);
      await access.writeFiles({
        for (final file in files)
          '$certsDir/${path.basename(file.path)}.new': file.readAsStringSync(),
      });
      replaced = true;
      await _runStep(access, scripts.replace);

      step = 'restarting the services';
      await _activate(node, access);

      step = 'the check after the renewal';
      final after = await _waitUntilHealthy(node, isCtrlNode);
      if (after != null) throw Exception(after);
    } catch (error) {
      echo('ERROR! ${node.name}: $step failed: ${_text(error)}');
      final state = await _undo(
        node,
        access,
        scripts,
        renewed,
        isCtrlNode: isCtrlNode,
        replaced: replaced,
      );
      throw CertificateRenewalException(step, _text(error), state);
    }

    try {
      await _runStep(access, scripts.cleanUp);
    } catch (error) {
      echo(
        'WARNING! ${node.name}: the old files $certsDir/*.previous were not '
        'removed: ${_text(error)}',
      );
    }
    return renewed;
  }

  static String _text(Object error) => '$error'.replaceFirst('Exception: ', '');

  static Future<String?> _reasonOf(Future<String?> Function() check) async {
    try {
      return await check();
    } catch (error) {
      return _text(error); // Such as a node that does not answer.
    }
  }

  static Future<void> _runStep(NodeAccess access, String script) async {
    final result = await access.run(script);
    if (!result.succeeded) {
      throw Exception('${result.exitText}: ${result.output.trim()}');
    }
  }

  Future<List<CertificateUnit>> _unitsOf(NodeAccess access) async =>
      parseCertificateUnits(
        (await access.run(
          certificateUnitsScript(certsDir),
          waitForSsh: true,
        )).output,
      );

  /// Why the services of [node] or etcd are not healthy, or null. After a
  /// change also when a service still uses the certificates of before.
  Future<String?> _problemOf(
    ClusterNode node,
    bool isCtrlNode, {
    bool afterChange = false,
  }) async {
    final units = await _unitsOf(accessTo(node));
    if (units.isEmpty) {
      return 'the node has none of the services ${certificateUnits.join(', ')}. '
          'Use --issue-only, and then `cluster init-ctrl` or '
          '`cluster init-node`, for a node that is not a part of the cluster '
          'yet';
    }
    if (units.any((unit) => unit.name == 'etcd') != isCtrlNode) {
      return isCtrlNode
          ? 'the project has a peer certificate for the node, but the node has '
                'no etcd'
          : 'the node has etcd, but the project has no peer certificate for it';
    }
    for (final unit in units) {
      if (unit.state != 'active') return '${unit.name} is ${unit.state}';
      if (afterChange && unit.source == CertificateSource.oldStoreCopy) {
        return '${unit.name} uses other certificates than those in $certsDir';
      }
    }

    final etcdNode = isCtrlNode ? node : ctrlNode;
    if (etcdNode == null) {
      throw ArgumentError.notNull('ctrlNode'); // A mistake of the caller.
    }
    final health = await accessTo(etcdNode).run(
      etcdctlCommand(etcdNode.name, [
        etcdEndpointOption(etcdNode),
        'endpoint',
        'health',
        '--cluster',
      ]),
    );
    return health.succeeded
        ? null
        : 'etcd is not healthy, asked on ${etcdNode.name} '
              '(${health.exitText}):\n${health.output.trim()}';
  }

  /// Waits until [node] is healthy two times in a row, because a service that
  /// fails can be active for a moment. Returns why it is not after [timeout].
  Future<String?> _waitUntilHealthy(ClusterNode node, bool isCtrlNode) async {
    final clock = Stopwatch()..start();
    var healthy = 0;
    while (true) {
      final problem = await _reasonOf(
        () => _problemOf(node, isCtrlNode, afterChange: true),
      );
      healthy = problem == null ? healthy + 1 : 0;
      if (healthy == 2) return null;
      if (problem != null && clock.elapsed >= timeout) return problem;
      await Future<void>.delayed(interval);
    }
  }

  /// Makes the services use the files that are in [certsDir] now.
  ///
  /// With [isUndo] a rebuild that fails is only a warning: the check
  /// afterwards tells whether the services are healthy.
  Future<void> _activate(
    ClusterNode node,
    NodeAccess access, {
    bool isUndo = false,
  }) async {
    final units = await _unitsOf(access);
    bool isOld(CertificateUnit unit) =>
        unit.source == CertificateSource.oldStoreCopy;

    if (units.any(isOld)) {
      final command = nixosRebuildCommand();
      echoFromNode(node.name, '> $command');
      final result = await access.run(command);
      echoFromNode(node.name, result.output);
      if (!result.succeeded) {
        final text = 'nixos-rebuild failed (${result.exitText})';
        if (!isUndo) throw Exception(text);
        echo('WARNING! ${node.name}: $text');
      }
      final old = (await _unitsOf(access)).where(isOld);
      if (old.isNotEmpty) {
        throw Exception(
          '${old.map((unit) => unit.name).join(', ')} still uses '
          'other certificates than those in $certsDir',
        );
      }
    }

    final direct = [
      for (final unit in units)
        if (unit.source == CertificateSource.files) '${unit.name}.service',
    ];
    if (direct.isNotEmpty) {
      echoFromNode(node.name, '> systemctl restart ${direct.join(' ')}');
      await _runStep(access, shellCommand(['systemctl', 'restart', ...direct]));
    }
  }

  /// Puts the certificates of before back on [node] and in the project.
  /// Returns a text that says which ones the node uses now.
  Future<String> _undo(
    ClusterNode node,
    NodeAccess access,
    CertificateFileScripts scripts,
    List<RenewedCertificate> renewed, {
    required bool isCtrlNode,
    required bool replaced,
  }) async {
    try {
      echo('${node.name}: putting the old certificates back');
      // Before the files were replaced, a `.previous` can only be one that a
      // killed run left: it is not the file to go back to.
      final result = await access.run(
        replaced ? scripts.putBack : scripts.cleanUp,
        waitForSsh: true,
      );
      if (!result.succeeded) {
        throw Exception('${result.exitText}: ${result.output.trim()}');
      }
    } catch (error) {
      if (!replaced) {
        putBackCerts(renewed);
        return 'The node uses its old certificates. Files $certsDir/*.new may '
            'be left there.';
      }
      // The project keeps the new files: the node may use them.
      return 'WARNING! It is not known which certificates the node uses: the '
          'old ones could not be put back (${_text(error)}). They are in '
          '$certsDir/<name>.previous on the node, and in the project in '
          '${renewed.map((c) => c.replacedDir.path).join(' and ')}.';
    }
    putBackCerts(renewed);
    if (!replaced) return 'The node uses its old certificates.';

    String? problem;
    try {
      await _activate(node, access, isUndo: true);
      problem = await _waitUntilHealthy(node, isCtrlNode);
    } catch (error) {
      problem = _text(error);
    }
    return problem == null
        ? 'The old certificates are back, and the node is healthy with them.'
        : 'WARNING! The old certificates are back in $certsDir, but the node '
              'is not healthy: $problem';
  }
}

/// Calls [renew] for each of [nodes], one after the other, and stops at the
/// first failure. Prints which nodes are done, and which certificates were
/// replaced. Returns whether every node was renewed.
Future<bool> renewNodes(
  List<ClusterNode> nodes,
  Future<List<RenewedCertificate>> Function(ClusterNode node) renew,
) async {
  String namesOf(Iterable<ClusterNode> some) =>
      some.isEmpty ? 'none' : some.map((node) => node.name).join(', ');

  final replaced = <String>[];
  var succeeded = true;
  var done = nodes.length;
  for (final (index, node) in nodes.indexed) {
    try {
      for (final certificate in await renew(node)) {
        final RenewedCertificate(:type, :info, replaced: old) = certificate;
        echo(
          '${node.name}: new ${certTypeName(type)} certificate, serial '
          '${info.serial}, until ${info.endDate}',
        );
        replaced.add(
          '${node.name} ${certTypeName(type)}, serial '
          '${old.serial}: until ${old.endDate}',
        );
      }
    } catch (error) {
      succeeded = false;
      done = index;
      echo(
        'ERROR! ${node.name}: '
        '${'$error'.replaceFirst('Exception: ', '')}',
      );
      break;
    }
  }

  echo('Renewed: ${namesOf(nodes.take(done))}');
  if (!succeeded) {
    echo('Failed: ${nodes[done].name}');
    echo('Not started: ${namesOf(nodes.skip(done + 1))}');
  }
  if (replaced.isNotEmpty) {
    echo(
      'The replaced certificates are not revoked: whoever has one with its '
      'key can use it until its own end date:',
    );
    for (final text in replaced) {
      echo('  $text');
    }
  }
  return succeeded;
}
