import 'dart:io';
import 'dart:math';

import 'package:args/command_runner.dart';
import 'package:dotenv/dotenv.dart';
import 'package:nix_infra/certificate_info.dart';
import 'package:nix_infra/certificate_renewal.dart';
import 'package:nix_infra/certificates.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/nixos_upgrade.dart';
import 'package:nix_infra/types.dart';

import 'shared.dart';
import 'utils.dart';

/// `cluster certs`. The options `-d`, `--ssh-key`, `--env` and `--debug` are
/// those of `cluster`.
class CertsCommand extends Command {
  @override
  final name = 'certs';
  @override
  final description = 'Show and renew the certificates of the nodes';

  CertsCommand() {
    addSubcommand(ListCertsCommand());
    addSubcommand(RenewCertsCommand());
  }
}

Future<(Directory, DotEnv)> _projectOf(Command command) async {
  final workingDir = await getWorkingDirectory(
    ancestorArgsWithOption(command, 'working-dir')?['working-dir'] ?? '.',
  );
  final env = await loadEnv(
    ancestorArgsWithOption(command, 'env')?['env'],
    workingDir,
  );
  return (workingDir, env);
}

class RenewCertsCommand extends Command {
  @override
  final name = 'renew';
  @override
  final description =
      'Issue new certificates with new keys and put them on '
      'the nodes, one node at a time. The old certificates are not revoked';

  RenewCertsCommand() {
    argParser
      ..addFlag(
        'batch',
        defaultsTo: false,
        help: 'List the certificates that are replaced, but do not ask',
      )
      ..addFlag(
        'issue-only',
        defaultsTo: false,
        negatable: false,
        help:
            'Issue the certificates in the project, but do not connect to '
            'a node. For nodes that `cluster init-ctrl` or `cluster '
            'init-node` sets up afterwards, and for certificates that have '
            'expired',
      )
      ..addOption(
        'ctrl-nodes',
        help:
            'Names of the control nodes (default: CTRL_NODES). Needed for '
            'a target that is not a control node: the first one is asked '
            'for the health of etcd',
      )
      ..addOption(
        'target',
        mandatory: true,
        help: 'Names of the nodes, separated by spaces',
      );
  }

  @override
  Future<void> run() async {
    final (workingDir, env) = await _projectOf(this);
    final bool debug =
        (globalResults?['debug'] == true) ||
        ancestorArgsWithOption(this, 'debug')?['debug'] == true;
    final bool batch = argResults!['batch'];
    final bool issueOnly = argResults!['issue-only'];
    final targets = splitNames(argResults!['target'], what: '--target');
    final sshKeyName = issueOnly
        ? env['SSH_KEY'] ?? ''
        : resolveSshKeyName(ancestorArgsWithOption(this, 'ssh-key'), env);

    final certificates = [
      for (final c in await listCertificates(workingDir, nodeNames: targets))
        if (c.isNode) c,
    ];
    // Only a control node has a peer certificate.
    bool isCtrlNode(ClusterNode node) => certificates.any(
      (c) => c.name == node.name && c.type == certTypeName(CertType.peer),
    );

    final provider = await getProvider(workingDir, env, sshKeyName);
    final found = await provider.getServers(only: targets);
    // In the order of --target, but the control nodes first.
    final byName = {for (final node in found) node.name: node};
    final inOrder = [for (final name in targets) byName[name]!];
    final nodes = [
      ...inOrder.where(isCtrlNode),
      ...inOrder.where((node) => !isCtrlNode(node)),
    ];
    final ctrlNode = issueOnly || nodes.every(isCtrlNode)
        ? null
        : (await provider.getServers(
            only: splitNames(
              argResults!['ctrl-nodes'] ?? env['CTRL_NODES'],
              what: '--ctrl-nodes (or CTRL_NODES)',
            ).take(1).toList(),
          )).first;

    echo(
      issueOnly
          ? 'New certificates will be issued in the project. No node is changed:'
          : 'The certificates of these nodes will be replaced, one node at a '
                'time in this order:',
    );
    final affected = [
      for (final node in nodes)
        [
          describeNode(node, provider),
          [
            for (final c in certificates)
              if (c.name == node.name) '${c.type} until ${c.info.endDate}',
          ].join(', '),
          if (!issueOnly)
            isCtrlNode(node)
                ? 'restarts etcd, with nixos-rebuild if needed'
                : 'restarts flannel and confd',
        ].join(': '),
    ];
    if (!issueOnly && nodes.any(isCtrlNode)) {
      affected.add(
        'NOTE: nixos-rebuild is needed when etcd uses copies of the '
        'certificates in the Nix store. It also activates every other change '
        'that is in /etc/nixos on the node.',
      );
      affected.add(
        'NOTE: with fewer than 3 control nodes, etcd is not '
        'available while it restarts.',
      );
    }
    areYouSure(
      'Are you sure you want to replace these certificates?',
      batch,
      affected: affected,
    );

    final pwdCaInt =
        env['INTERMEDIATE_CA_PASS'] ??
        readPassword(ReadPasswordEnum.caIntermediate, batch);
    final certEmail =
        env['CERT_EMAIL'] ?? readInput('certificate e-mail', batch);

    Future<List<RenewedCertificate>> issue(ClusterNode node) => renewCerts(
      workingDir,
      node,
      [CertType.tls, if (isCtrlNode(node)) CertType.peer],
      passwordIntermediateCa: pwdCaInt,
      certEmail: certEmail,
      certCountryCode: env['CERT_COUNTRY_CODE'] ?? 'SE',
      certStateProvince: env['CERT_STATE_PROVINCE'] ?? 'unknown',
      certCompany: env['CERT_COMPANY'] ?? 'unknown',
      batch: batch,
      debug: debug,
    );

    final deployment = CertificateDeployment(
      accessTo: (node) => SshNodeAccess(workingDir, node),
      ctrlNode: ctrlNode,
    );
    final succeeded = await renewNodes(
      nodes,
      (node) => issueOnly
          ? issue(node)
          : deployment.renewNode(
              node,
              () => issue(node),
              isCtrlNode: isCtrlNode(node),
            ),
    );
    if (!succeeded) exit(1);
    if (issueOnly) {
      echo(
        'The new certificates are not on the nodes yet: run `cluster '
        'init-ctrl` for control nodes, and `cluster init-node` for the '
        'others.',
      );
    }
  }
}

class ListCertsCommand extends Command {
  @override
  final name = 'list';
  @override
  final description =
      'List the certificates of the project with their end '
      'dates. Does not connect to a node. Exits with code 1 when one is expired';

  ListCertsCommand() {
    argParser.addOption(
      'target',
      help: 'Names of the nodes, separated by spaces (default: all)',
    );
  }

  @override
  Future<void> run() async {
    final (workingDir, env) = await _projectOf(this);
    final String? target = argResults!['target'];
    final certificates = await listCertificates(
      workingDir,
      nodeNames: target == null ? null : splitNames(target, what: '--target'),
    );

    Map<String, String>? addresses;
    try {
      // No SSH key is needed: the command does not log in.
      final provider = await getProvider(workingDir, env, env['SSH_KEY'] ?? '');
      addresses = {
        for (final node in await provider.getServers()) node.name: node.ipAddr,
      };
    } on Exception catch (e) {
      echo(
        'WARNING! The addresses were not compared with those of the nodes: '
        '${'$e'.replaceFirst('Exception: ', '')}',
      );
    }

    final now = DateTime.now();
    final rows = [
      ['NODE', 'TYPE', 'ADDRESS', 'END DATE', 'DAYS LEFT', ''],
      for (final certificate in certificates)
        [
          certificate.name,
          certificate.type,
          if (certificate.info.addressText.isEmpty)
            '-'
          else
            certificate.info.addressText,
          certificate.info.endDate,
          '${certificate.info.daysLeftAt(now)}',
          certificateMarks(
            certificate,
            now: now,
            addresses: addresses,
          ).join(', '),
        ],
    ];
    final widths = [
      for (var column = 0; column < rows.first.length; column++)
        rows.map((row) => row[column].length).reduce(max),
    ];
    for (final row in rows) {
      echo(
        [
          for (final (column, text) in row.indexed)
            text.padRight(widths[column]),
        ].join('  ').trimRight(),
      );
    }

    if (certificates.any((c) => c.info.isExpiredAt(now))) exit(1);
  }
}
