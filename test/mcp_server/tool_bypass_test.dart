// What the MCP tools that run a command of the caller send to a node:
// systemctl, journalctl, cscli, etcd and remote-command (its rules are tested
// in remote_command_rules_test.dart).
//
// Each tool runs through its `callback`, with a fake provider and a function
// that records the command instead of sending it:
// - an attack is refused with a reason, before a node is looked up;
// - for an ordinary call the exact text is checked, and that a shell reads
//   the same words from it that the parser understood.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

import '../../bin/mcp_server/command_limits.dart';
import '../../bin/mcp_server/cscli.dart';
import '../../bin/mcp_server/etcd.dart';
import '../../bin/mcp_server/journalctl.dart';
import '../../bin/mcp_server/node_command_tool.dart';
import '../../bin/mcp_server/remote_command.dart';
import '../../bin/mcp_server/system_stats.dart';
import '../../bin/mcp_server/systemctl.dart';

class _FakeProvider implements InfrastructureProvider {
  final nodes = [
    ClusterNode('etcd001', '192.0.2.1', 1, 'key'),
    ClusterNode('web-1', '192.0.2.2', 2, 'key'),
  ];

  /// The names of each call of [getServers].
  final lookups = <List<String>?>[];

  @override
  Future<Iterable<ClusterNode>> getServers({List<String>? only}) async {
    lookups.add(only);
    return nodes.where((n) => only == null || only.contains(n.name));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _FakeProvider provider;
  late List<
      ({
        String node,
        String command,
        Duration? timeout,
        (Duration?, int?) limits,
      })> sent;
  late Map<String, NodeCommandTool> tools;

  setUp(() {
    provider = _FakeProvider();
    sent = [];
    Future<String> record(Directory workingDir, ClusterNode node, String cmd,
        {Duration? connectTimeout,
        Duration? runTimeout,
        int? maxOutputBytes}) async {
      sent.add((
        node: node.name,
        command: cmd,
        timeout: connectTimeout,
        limits: (runTimeout, maxOutputBytes),
      ));
      return 'output of ${node.name}';
    }

    final dir = Directory.systemTemp;
    const timeout = Duration(seconds: 7);
    const limits =
        CommandLimits(timeout: Duration(seconds: 21), maxOutputBytes: 4242);
    tools = {
      'systemctl': SystemCtl(
          workingDir: dir,
          sshKeyName: 'key',
          provider: provider,
          sshConnectTimeout: timeout,
          commandLimits: limits,
          runRemote: record),
      'journalctl': JournalCtl(
          workingDir: dir,
          sshKeyName: 'key',
          provider: provider,
          sshConnectTimeout: timeout,
          commandLimits: limits,
          runRemote: record),
      'cscli': Cscli(
          workingDir: dir,
          sshKeyName: 'key',
          provider: provider,
          sshConnectTimeout: timeout,
          commandLimits: limits,
          runRemote: record),
      'etcd': ControlPlaneEtcd(
          workingDir: dir,
          sshKeyName: 'key',
          provider: provider,
          sshConnectTimeout: timeout,
          commandLimits: limits,
          runRemote: record),
      'remote-command': RemoteCommand(
          workingDir: dir,
          sshKeyName: 'key',
          provider: provider,
          sshConnectTimeout: timeout,
          commandLimits: limits,
          runRemote: record),
    };
  });

  test('system-stats passes the limits on', () async {
    final limits = <(Duration?, int?)>[];
    await SystemStats(
      workingDir: Directory.systemTemp,
      sshKeyName: 'key',
      provider: provider,
      commandLimits: const CommandLimits(
          timeout: Duration(seconds: 21), maxOutputBytes: 4242),
      runRemote: (_, _, _,
          {connectTimeout, runTimeout, maxOutputBytes}) async {
        limits.add((runTimeout, maxOutputBytes));
        return '';
      },
    ).callback(args: {'target': 'web-1', 'operation': 'all'});
    expect(limits, [(const Duration(seconds: 21), 4242)]);
  });

  Future<({String text, bool isError})> call(
      String tool, Map<String, dynamic> args) async {
    final result = await tools[tool]!.callback(args: args);
    return (
      text: (result.content.single as TextContent).text,
      isError: result.isError ?? false,
    );
  }

  /// Expects that [args] are refused with a reason that contains [reason].
  Future<void> expectRefused(
      String tool, Map<String, dynamic> args, String reason) async {
    final result = await call(tool, {'target': 'etcd001', ...args});
    expect(sent, isEmpty);
    expect(provider.lookups, isEmpty);
    expect(result.isError, isTrue);
    expect(result.text, startsWith('Error: Command not allowed - '));
    expect(result.text, contains(reason));
  }

  // An ordinary call of each tool. The attacks are added to each field.
  const ordinary = {
    'systemctl': {
      'command': 'status',
      'units': 'nginx',
      'options': '--full',
    },
    'journalctl': {'options': '-u nginx', 'matches': '_PID=1'},
    'cscli': {
      'command': 'decisions',
      'subcommand': 'list',
      'options': '-o json',
    },
    'etcd': {'query': 'get /x --prefix'},
    'remote-command': {'command': 'df -h'},
  };

  group('attacks', () {
    // What is added to a field, and what the reason names.
    const attacks = {
      'line break': ('\nid', 'line break'),
      'line break at the end': ('\n', 'line break'),
      'carriage return': ('\rid', 'carriage return'),
      'null character': ('\u0000id', 'U+0000'),
      'Unicode line separator': ('\u2028id', 'U+2028'),
      'single &': (' & id', '"&"'),
      '&&': (' && id', '"&"'),
      ';': ('; id', '";"'),
      '|': (' | id', '"|"'),
      '>': (' > /tmp/x', '">"'),
      '<': (' < /etc/shadow', '"<"'),
      r'$( )': (r' $(id)', r'"$"'),
      r'$( ) in double quotes': (r' "$(id)"', r'"$"'),
      'backtick': (' `id`', '"`"'),
      '; hidden by a backslash in single quotes': (r" 'a\' ; id ; '", '";"'),
      'line break in quotes': (" 'a\nid'", 'line break'),
      'escaped blank': (r' a\ b', r'"\"'),
      'open quote': (" 'a", 'not closed'),
      '--': (' -- id', '"--"'),
      'unknown option': (' --exec=id', '"--exec"'),
    };
    ordinary.forEach((tool, fields) {
      for (final field in fields.keys) {
        attacks.forEach((name, attack) {
          // There a pipe is allowed: remote_command_rules_test.dart.
          if (tool == 'remote-command' && name == '|') return;
          final (added, reason) = attack;
          test('$tool, $field: $name', () async {
            await expectRefused(
                tool, {...fields, field: '${fields[field]}$added'}, reason);
          });
        });
      }
    });

    // One tool, one field, and what the reason names.
    const single = [
      // Abbreviated options, which getopt_long would complete
      ('systemctl', {'command': 'status', 'options': '--hos=x'}, '"--hos"'),
      ('journalctl', {'options': '--foll'}, '"--foll"'),
      ('journalctl', {'options': '--vacuum-s=1'}, '"--vacuum-s"'),
      (
        'cscli',
        {'command': 'decisions list', 'options': '--conf=/tmp/x'},
        '"--conf"'
      ),
      ('etcd', {'query': 'get /x --endpoint=http://evil:1'}, '"--endpoint"'),
      // Commands and options that change, do not end or reach elsewhere
      ('systemctl', {'command': 'stop', 'units': 'nginx'}, '"stop"'),
      ('systemctl', {'command': 'status', 'units': '-Hevil'}, '"-H"'),
      ('systemctl', {'command': 'status', 'units': '-H,evil'}, '"-H"'),
      ('journalctl', {'options': '-xf'}, '"-f"'),
      ('journalctl', {'options': '--cursor-file=/x'}, '"--cursor-file"'),
      ('cscli', {'command': 'decisions', 'subcommand': 'delete'}, 'delete'),
      (
        'cscli',
        {'command': 'explain', 'options': '--crowdsec /x'},
        '"--crowdsec"'
      ),
      // cscli would read `other` as a subcommand
      ('cscli', {'command': 'metrics', 'options': '-o json other'}, '"other"'),
      ('etcd', {'query': 'watch /x -- id'}, '"--"'),
      ('etcd', {'query': 'watch /x id'}, '"watch"'),
      ('etcd', {'query': 'check perf'}, '"check perf"'),
      ('etcd', {'query': 'get /x --endpoints=http://evil:1'}, '"--endpoints"'),
      ('etcd', {'query': 'get /x --endpoints http://evil:1'}, '"--endpoints"'),
      ('etcd', {'query': 'put /x 1'}, '"put"'),
    ];
    for (final (tool, args, reason) in single) {
      test('$tool $args', () => expectRefused(tool, args, reason));
    }
  });

  group('ordinary calls', () {
    const etcdEnvironment = 'export ETCDCTL_DIAL_TIMEOUT=3s\n'
        'export ETCDCTL_CACERT=/root/certs/ca-chain.cert.pem\n'
        "export ETCDCTL_CERT='/root/certs/etcd001-client-tls.cert.pem'\n"
        "export ETCDCTL_KEY='/root/certs/etcd001-client-tls.key.pem'\n"
        'export ETCDCTL_API=3\n';

    // The call, and the words that the program is started with.
    const calls = [
      (
        'systemctl',
        {
          'command': 'status',
          'units': 'nginx, sshd.service,podman-*',
          'options': '--full -n 5',
        },
        [
          'systemctl', '--no-pager', 'status', '--full', '-n', '5', //
          'nginx', 'sshd.service', 'podman-*',
        ],
      ),
      (
        'systemctl',
        {'command': 'show nginx', 'options': '--property="MainPID,User"'},
        [
          'systemctl', '--no-pager', 'show', '--property=MainPID,User', //
          'nginx',
        ],
      ),
      (
        'journalctl',
        {
          'options': '--since "1 hour ago" -g \'it.s \\d+\' -b -1',
          'matches': '_SYSTEMD_UNIT=nginx.service MESSAGE="it\'s # ~ {a,b}"',
        },
        [
          'journalctl', '--no-pager', '--lines=1000', '--since=1 hour ago', //
          '-g', r'it.s \d+', '-b-1', '_SYSTEMD_UNIT=nginx.service',
          "MESSAGE=it's # ~ {a,b}",
        ],
      ),
      (
        'journalctl',
        <String, String>{},
        ['journalctl', '--no-pager', '--lines=1000'],
      ),
      (
        'cscli',
        {
          'command': 'alerts',
          'subcommand': 'inspect',
          'options': '-d 42 -o json',
        },
        ['sudo', 'cscli', 'alerts', 'inspect', '-d', '-o', 'json', '42'],
      ),
      (
        'etcd',
        {'query': 'get "/my key" --prefix -w json'},
        ['etcdctl', 'get', '--prefix', '-w', 'json', '/my key'],
      ),
      (
        'etcd',
        {'query': 'endpoint health --cluster'},
        ['etcdctl', 'endpoint', 'health', '--cluster'],
      ),
      (
        'remote-command',
        {'command': 'stat -c "%n %s" "/etc/nixos/my file"'},
        ['stat', '-c', '%n %s', '/etc/nixos/my file'],
      ),
    ];
    for (final (tool, args, words) in calls) {
      test('$tool $args', () async {
        final result = await call(tool, {'target': 'etcd001', ...args});
        expect(result.isError, isFalse, reason: result.text);

        final quoted =
            words.map((w) => "'${w.replaceAll("'", r"'\''")}'").join(' ');
        expect(sent.single.command,
            tool == 'etcd' ? '$etcdEnvironment$quoted' : quoted);
        expect(sent.single.timeout, const Duration(seconds: 7));
        expect(sent.single.limits, (const Duration(seconds: 21), 4242));

        // A shell reads the same words.
        final program = sent.single.command.split('\n').last;
        final shell = await Process.run(
            '/bin/sh', ['-c', 'printf "%s\\n" $program']);
        expect(shell.stdout, words.map((w) => '$w\n').join());
      });
    }
  });

  group('target', () {
    test('names are trimmed and empty ones are dropped', () async {
      final result = await call('systemctl',
          {'target': ' web-1 ,, etcd001,', 'command': 'list-units'});
      expect(provider.lookups.single, ['web-1', 'etcd001']);
      expect(sent.map((s) => s.node), unorderedEquals(['web-1', 'etcd001']));
      expect(result.text, contains('output of web-1'));
    });

    test('a target without a name is an error', () async {
      for (final target in [null, '', ' , ']) {
        for (final tool in tools.keys.where((tool) => tool != 'etcd')) {
          final result =
              await call(tool, {'target': target, ...ordinary[tool]!});
          expect(result.isError, isTrue);
          expect(result.text, contains('No target given'));
        }
      }
      expect(sent, isEmpty);
      expect(provider.lookups, isEmpty);
    });

    test('a node that is not found is an error', () async {
      for (final tool in tools.keys) {
        final result = await call(tool, {'target': 'nope', ...ordinary[tool]!});
        expect(result.isError, isTrue);
        expect(result.text, contains('"nope"'));
      }
      expect(sent, isEmpty);
    });

    test('etcd takes one node, by default etcd001', () async {
      await call('etcd', {'query': 'version'});
      expect(sent.single.node, 'etcd001');
      final result =
          await call('etcd', {'target': 'etcd001,web-1', 'query': 'version'});
      expect(result.isError, isTrue);
      expect(sent, hasLength(1));
    });
  });
}
