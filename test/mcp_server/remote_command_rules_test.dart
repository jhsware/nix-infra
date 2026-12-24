// The rules of the MCP tool remote-command: what it refuses, the exact text
// that runs on a node, and the check of the real path on the node, for which
// the text runs in a local shell.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../bin/mcp_server/utils/remote_command_builder.dart';
import '../../bin/mcp_server/utils/remote_command_rules.dart';
import '../../bin/mcp_server/utils/strict_command.dart';

void main() {
  Matcher refuses([String reason = '']) => throwsA(isA<StrictCommandException>()
      .having((e) => e.reason, 'reason', contains(reason)));

  void expectRefused(String command, [String reason = '']) => expect(
      () => buildRemoteCommand(command), refuses(reason),
      reason: command);

  group('refused programs', () {
    const removed = [
      // They start programs, change the machine, or do not end
      'env', 'find', 'echo', 'mount', 'iptables', 'fdisk', 'strace', //
      'ltrace', 'perf', 'tcpdump', 'nix-prefetch-url', 'htop', 'iotop',
      'iftop', 'nethogs',
      // No use here, or no short and certain rule
      'jobs', 'ulimit', 'sar', 'lshw', 'file', 'traceroute',
      '/proc/cpuinfo', '/proc/meminfo',
      // Never allowed
      'rm', 'sh', 'bash', 'sudo', 'curl', 'kill', 'xargs', 'awk', 'sed',
      // Other ways to write an allowed program
      '/bin/ls', './ls', 'LS', 'FOO=1',
    ];
    for (final program in removed) {
      test(program, () {
        expectRefused(program, 'The program "$program" is not allowed');
        expectRefused('df | $program', 'The program "$program"');
      });
    }

    test('an empty command', () {
      expectRefused('', 'Empty command');
      expectRefused('  ', 'Empty command');
      expectRefused("''", 'The program "" is not allowed');
    });
  });

  group('refused characters', () {
    const refused = {
      ';': 'df ; id',
      '&&': 'df && id',
      '||': 'df || id',
      '&': 'df & id',
      '& at the end': 'df &',
      '|&': 'df |& id',
      '>': 'df > /tmp/x',
      '>>': 'df >> /tmp/x',
      '<': 'tail < /etc/shadow',
      r'$': r'ls $HOME',
      r'$( )': r'ls $(id)',
      '`': 'ls `id`',
      '(': '(df)',
      ')': 'df )',
      'line break': 'df\nid',
      'line break at the end': 'df\n',
      'carriage return': 'df\rid',
      '| at the start': '| df',
      '| at the end': 'df |',
      '| in quotes': 'pgrep "a|b"',
      '; in quotes': "pgrep 'a;b'",
      'line break in quotes': "pgrep 'a\nb'",
      'backslash': r'df \; id',
    };
    refused.forEach((name, command) {
      test(name, () => expectRefused(command, 'Make a separate call'));
    });

    test('a quote that is not closed', () {
      expectRefused('df "a', 'not closed');
      expectRefused('df "a | id', 'The character "|"');
      // For the shell and for the builder the first quoted part ends at \'.
      expectRefused("df 'a\\' | id | ls '");
    });

    test('a long command', () {
      expectRefused('ls /${'a' * maxCommandLength}', 'longer than');
    });
  });

  group('refused options and words', () {
    // They change the machine, start a program, write or read a file of the
    // caller's choice, or do not end.
    const refused = [
      'ip netns exec x id', 'ip link set eth0 down', 'ip l s eth0 down', //
      'ip addr add 192.0.2.1/24 dev eth0', 'ip addr flush dev eth0',
      'ip route del default', 'ip a a 192.0.2.1 dev eth0', 'ip monitor',
      'ip -batch /tmp/x', 'ip -b /tmp/x', 'ip --batch /tmp/x', 'ip -force link',
      'ip -n x addr', 'ip -netns x addr', 'ip vrf exec x id', 'ip',
      'ip link show type ../../../tmp/x', 'ip link shutdown eth0',
      'fuser -k 80/tcp', 'fuser -mk /var', 'fuser --kill /var', 'fuser',
      'fuser -v -KILL /var', 'fuser -v var',
      'ss -K', 'ss --kill', 'ss -tK', 'ss -D /tmp/x', 'ss --diag=/tmp/x',
      'ss -E', 'ss -F /tmp/x', 'ss -N x',
      'dmesg -C', 'dmesg --clear', 'dmesg -c', 'dmesg -D', 'dmesg -E',
      'dmesg -n 1', 'dmesg -w', 'dmesg -W', 'dmesg -F /tmp/x', 'dmesg -H',
      'dmesg -Tw',
      'hostnamectl set-hostname x', 'hostnamectl hostname x',
      'hostnamectl status x', 'hostnamectl -H x',
      'arp -d x', 'arp -s x y', 'arp -f /tmp/x',
      'dmidecode --dump-bin /tmp/x', 'dmidecode --from-dump /tmp/x',
      'dmidecode -d /tmp/x',
      'sar -o /tmp/x', 'sar -f /tmp/x', 'lshw -dump /tmp/x',
      'last -f /tmp/x', 'who /tmp/x', 'w -x',
      'ping example.com', 'ping -c 11 example.com', 'ping -c 0 example.com',
      'ping -f -c 1 example.com', 'ping -c 1 -i 0 example.com',
      'ping -c 1 a b', 'ping -c 1',
      'vmstat 1', 'vmstat 1 11', 'vmstat 0 1', 'vmstat 6 1', 'vmstat 1 1 1',
      'iostat 1', 'iostat -x 1', 'iostat sda 1', 'mpstat 1', 'mpstat -P ALL 1',
      'free -s 1', 'free -s 1 -c 5', 'netstat -c', 'netstat -tc',
      'dig -f /tmp/x', 'dig -k /tmp/x', 'dig @192.0.2.1 example.com',
      'dig +qid=1 x', 'nslookup', 'nslookup a 192.0.2.1', 'nslookup -type=mx a',
      'du --files0-from=/tmp/x', 'du -X /tmp/x /var', 'du',
      'df --files0-from=/tmp/x',
      'top', 'top -b', 'top -n 1', 'top -b -n 4', 'top -b -n 0', 'top -bn1',
      'top -b -n 1 -d 60',
      'tail -f /var/log/x', 'tail -F /var/log/x', 'tail --follow /var/log/x',
      'tail --fol /var/log/x', 'tail --follow=name /var/log/x',
      'tail -n 1 --retry /var/log/x', 'tail --pid=1 /var/log/x',
      'tail -n 1f /var/log/x',
      'lsof +r', 'lsof +r1', 'lsof -r 1', 'lsof +m /tmp/x', 'lsof -D b',
      'lsof +D /', 'lsof /var', 'lsof -i @example.com',
      'findmnt -p', 'findmnt --poll', 'findmnt -F /tmp/x',
      'lsblk --sysroot /tmp', 'lscpu -s /tmp', 'lsmem -s /tmp',
      'lspci -Q', 'lspci -F /tmp/x', 'lspci -i /tmp/x', 'lspci -xxx',
      'lspci -M', 'lsusb -D /dev/x', 'sensors -s', 'sensors -c /tmp/x',
      'locate -d /tmp/x y', 'whereis -B /tmp -f x', 'which --read-alias',
      'uptime -- x', 'ls --hyperlink', 'ls var', 'ls ../etc', 'ls /a/../b',
      'ls /var/log/*', 'ls ~', 'stat', 'stat var', 'lsattr var',
      // The environment of processes
      'ps e', 'ps auxe', 'ps auxww e', 'ps -o environ', 'ps -o pid,env',
      'ps -eo pid', 'ps o environ', 'ps -C e -u ax',
      // The kernel loads a module with the name of a device it does not know
      'ss dev = softdog', 'ss src link:*:softdog', 'ss src [fe80::1%softdog]',
      'ss dst fe80::1%softdog', 'ss src example.com', "ss 'dev = softdog'",
      'ip addr show ..', 'ip addr show dev ..', 'ip addr show dev a/b',
      'ip link show dev', 'ip link show type softdog', 'ip rule show softdog',
      'ip route show softdog', 'ip route show table softdog',
      // They take memory without a bound
      'pgrep a{30000}{30000}', 'pgrep a++++++++++++++++', 'pgrep a+*?+*?',
      'df | tail -n 999999', 'df | tail -c 99999999',
      // It starts man
      'systemctl help sshd',
      // fuser does not know --namespace=tcp
      'fuser --namespace tcp 22',
    ];
    for (final command in refused) {
      test(command, () => expectRefused(command));
    }

    test('no rule names an option as allowed and as refused', () {
      remoteCommandRules.forEach((program, rule) {
        final allowed = rule.options.expand((option) => option.names).toSet();
        expect(allowed.intersection(rule.refused.keys.toSet()), isEmpty,
            reason: program);
        expect(allowed, containsAll(rule.required.keys), reason: program);
        expect(allowed, containsAll(rule.spellings.values.toSet()),
            reason: program);
        expect(allowed, containsAll(rule.sentAs.keys), reason: program);
      });
    });
  });

  group('the command that runs on a node', () {
    const calls = {
      'df -h': "'df' '-h'",
      'ps aux | tail -n 5':
          "'ps' 'aux' | (ulimit -v 524288 2>/dev/null; 'tail' '-n' '5')",
      'ps  aux|tail  -n  5 ':
          "'ps' 'aux' | (ulimit -v 524288 2>/dev/null; 'tail' '-n' '5')",
      'ip addr show': "'ip' 'addr' 'show'",
      'ip a': "'ip' 'a'",
      'ip addr show up': "'ip' 'addr' 'show' 'up'",
      'ip -br -4 addr show dev eth0':
          "(for f in 'eth0'; do [ -d \"/sys/class/net/\$f\" ] || "
              "{ printf 'no such network device: %s\\n' \"\$f\" >&2; "
              "exit 1; }; done; "
              "'ip' '--brief' '-4' 'addr' 'show' 'dev' 'eth0')",
      'ip route show 192.0.2.0/24': "'ip' 'route' 'show' '192.0.2.0/24'",
      'ip route show default': "'ip' 'route' 'show' 'default'",
      'ip neigh show nud stale': "'ip' 'neigh' 'show' 'nud' 'stale'",
      "pgrep -a 'post.*gres'":
          "(ulimit -v 524288 2>/dev/null; 'pgrep' '-a' 'post.*gres')",
      'ip r list table all': "'ip' 'r' 'list' 'table' 'all'",
      'ip link show type bridge': "'ip' 'link' 'show' 'type' 'bridge'",
      'hostnamectl': "'hostnamectl'",
      'hostnamectl status': "'hostnamectl' 'status'",
      'ls -la /root': "'ls' '-l' '-a' '/root'",
      "ls '/var/log/it is'": "'ls' '/var/log/it is'",
      'ls "/var/it\'s"': r"'ls' '/var/it'\''s'",
      'du -h --max-depth=1 /var': "'du' '-h' '--max-depth=1' '/var'",
      'ss -tulpn': "'ss' '-t' '-u' '-l' '-p' '-n'",
      'ss -t state established sport = :22':
          "'ss' '-t' 'state' 'established' 'sport' '=' ':22'",
      'lsof -i :22 -s TCP:LISTEN -n':
          "'lsof' '-i:22' '-sTCP:LISTEN' '-n'",
      'lsof -i -P': "'lsof' '-i' '-P'",
      'ss -tn dst 192.0.2.0/24 or dst [2001:db8::1]:443':
          "'ss' '-t' '-n' 'dst' '192.0.2.0/24' 'or' 'dst' "
              "'[2001:db8::1]:443'",
      'top -b -n 1 -w 200': "HOME='/proc' 'top' '-b' '-n' '1' '-w200'",
      'vmstat': "'vmstat'",
      'vmstat 1 5': "'vmstat' '1' '5'",
      'iostat -x 5 10': "'iostat' '-x' '5' '10'",
      'mpstat -P ALL 1 2': "'mpstat' '-P' 'ALL' '1' '2'",
      'ping -c 3 example.com': "'ping' '-c' '3' 'example.com'",
      'ping -c 10 2001:db8::1': "'ping' '-c' '10' '2001:db8::1'",
      'dig +short example.com MX': "'dig' '+short' 'example.com' 'MX'",
      'fuser -v -n tcp 22': "'fuser' '-v' '-n' 'tcp' '22'",
      'dmesg -T --level err,warn': "'dmesg' '-T' '--level=err,warn'",
      // -e shows environments when ps reads its options as BSD options
      'ps -ef': "'ps' '-A' '-f'",
      'ps -e -f -o pid,args --sort=-%cpu':
          "'ps' '-A' '-f' '--format=pid,args' '--sort=-%cpu'",
      // An unknown user makes ps read the words again: no word may be an `e`
      'ps -u e -p 1': "'ps' '--user=e' '--pid=1'",
      'cat | tail -n 1 | cat -n': null,
      'df | cat -n':
          "'df' | (ulimit -v 524288 2>/dev/null; 'cat' '-n')",
      'df -h /var /':
          "(for f in '/var' '/'; do [ -f \"\$f\" ] || [ -d \"\$f\" ] || "
              "{ printf 'refused, not a file or folder: %s\\n' \"\$f\" >&2; "
              "exit 1; }; done; 'df' '-h' '/var' '/')",
      // Their own parsers
      'systemctl': "'systemctl' '--no-pager' 'list-units'",
      ' systemctl status nginx':
          "'systemctl' '--no-pager' 'status' 'nginx'",
      'systemctl list-units --failed | tail -n 3':
          "'systemctl' '--no-pager' 'list-units' '--failed' | "
              "(ulimit -v 524288 2>/dev/null; 'tail' '-n' '3')",
      'journalctl -u nginx --since "1 hour ago"':
          "'journalctl' '--no-pager' '--lines=1000' '-u' 'nginx' "
              "'--since=1 hour ago'",
    };
    calls.forEach((command, text) {
      test(command, () {
        if (text == null) {
          expectRefused(command, 'Name a file');
        } else {
          expect(buildRemoteCommand(command), text);
        }
      });
    });

    test('systemctl and journalctl are held to their own parsers', () {
      expectRefused('systemctl stop nginx', 'systemctl: Command "stop"');
      expectRefused('df | systemctl restart nginx', '"restart"');
      expectRefused('systemctl -H x status', '"-H"');
      expectRefused('journalctl -f', '"-f"');
      expectRefused('journalctl --vacuum-size=1', '"--vacuum-size"');
      expectRefused('"systemctl" stop nginx', 'without quotes');
      expectRefused('sys"temctl" status', 'without quotes');
    });

    test('every program has a rule that builds a command', () {
      expect(remoteCommandPrograms, contains('systemctl'));
      expect(remoteCommandPrograms, contains('df'));
      expect(remoteCommandPrograms.toSet(), hasLength(
          remoteCommandRules.length + 2));
    });
  });

  group('cat and tail', () {
    test('paths outside the allowed folders are refused', () {
      const paths = [
        '/etc/shadow', '/run/keys/x', '/root/certs/x', '/root/secrets/x', //
        '/etc/nixos', '/var/log', '/etc/nixos-x/a', '/var/logs/a', //
        '/etc/nixos/../shadow', '/var/log/..', 'etc/nixos/a', 'a', './a',
        '/proc/1/environ', '/proc/self/environ', '/proc/kcore',
        '/proc/cpuinfo/../1/environ', '/proc/pressure/x', '//etc/shadow',
        '/var/log/*', '/',
      ];
      for (final path in paths) {
        expectRefused('cat $path');
        expectRefused('tail -n 5 $path');
        expectRefused('cat /var/log/a $path');
        expectRefused('df | cat $path');
      }
    });

    test('without a file only after a pipe', () {
      expectRefused('cat', 'Name a file');
      expectRefused('tail -n 5', 'Name a file');
      expect(buildRemoteCommand('df | tail -n 5'),
          "'df' | (ulimit -v 524288 2>/dev/null; 'tail' '-n' '5')");
    });
  });

  // The checks on the node, run in a local shell up to the program.
  group('the check of operands on the node', () {
    ProcessResult run(String command) =>
        Process.runSync('/bin/sh', ['-c', buildRemoteCommand(command)]);

    test('df opens files and folders only, no device', () {
      final link = Directory.systemTemp.createTempSync('nix_infra_df_');
      addTearDown(() => link.deleteSync(recursive: true));
      Link('${link.path}/device').createSync('/dev/null');
      for (final path in ['/dev/null', '${link.path}/device', '/no/such']) {
        final result = run('df / $path');
        expect(result.exitCode, 1, reason: path);
        expect(result.stdout, '', reason: path);
        expect(result.stderr, 'refused, not a file or folder: $path\n');
      }
      expect(run('df /').exitCode, 0);
    });

    test('ip gets only the names of devices that exist', () {
      for (final command in [
        'ip addr show dev softdog0', 'ip link show softdog0', //
        'ip route show oif softdog0', 'ip neigh show dev softdog0',
      ]) {
        final result = run(command);
        expect(result.exitCode, 1, reason: command);
        expect(result.stderr, 'no such network device: softdog0\n');
      }
    });
  });

  // The generated text in a local shell, with a temporary folder as the
  // allowed folder.
  group('the check of the real path', () {
    late Directory dir;
    late String logs;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nix_infra_real_path_');
      // On macOS the temporary folder is itself behind a symbolic link.
      final root = dir.resolveSymbolicLinksSync();
      logs = '$root/logs';
      Directory('$logs/app').createSync(recursive: true);
      Directory('$root/logs-other').createSync();
      File('$logs/a.log').writeAsStringSync('1\n2\n3\n');
      File('$logs/it\'s b.log').writeAsStringSync('b\n');
      File('$root/secret').writeAsStringSync('SECRET\n');
      File('$root/logs-other/x').writeAsStringSync('SECRET\n');
      Link('$logs/inside').createSync('$logs/a.log');
      Link('$logs/outside').createSync('$root/secret');
      Link('$logs/relative').createSync('../secret');
      Link('$logs/folder').createSync(root);
      Link('$logs/other').createSync('$root/logs-other/x');
      Link('$logs/chain').createSync('$logs/outside');
      // The real name ends with a line break; the name without it is a link.
      File('$logs/app/x\n').writeAsStringSync('line break\n');
      Link('$logs/app/x').createSync('$root/secret');
      Link('$logs/app/trick').createSync('$logs/app/x\n');
    });

    tearDown(() => dir.deleteSync(recursive: true));

    Future<ProcessResult> run(String command) => Process.run('/bin/sh',
        ['-c', buildRemoteCommand(command, folders: ['/no/such', logs])]);

    test('reads files in the folder, also through a link inside it', () async {
      expect((await run('cat $logs/a.log')).stdout, '1\n2\n3\n');
      expect((await run('cat $logs/inside')).stdout, '1\n2\n3\n');
      expect((await run('tail -n 1 $logs/a.log')).stdout, '3\n');
      expect((await run('cat "$logs/it\'s b.log" $logs/a.log')).stdout,
          'b\n1\n2\n3\n');
      expect((await run('cat $logs/a.log | tail -n 2')).stdout, '2\n3\n');
      expect((await run('tail -n 1 $logs/a.log | cat -n')).stdout,
          matches(RegExp(r'^ +1\t3\n$')));
      expect((await run('cat $logs/app/trick')).stdout, 'line break\n');
    });

    test('refuses a link that leaves the folder', () async {
      for (final name in [
        'outside', 'relative', 'folder/secret', 'other', 'chain', 'app/x', //
      ]) {
        for (final command in ['cat', 'tail -n 5', 'cat $logs/a.log']) {
          final result = await run('$command $logs/$name');
          expect(result.exitCode, 1, reason: name);
          expect(result.stdout, '', reason: name);
          expect(result.stderr, contains('outside the allowed folders'));
        }
        final piped = await run('cat $logs/$name | cat');
        expect(piped.stdout, '', reason: name);
      }
    });

    test('refuses a folder and a file that does not exist', () async {
      final folder = await run('cat $logs/app');
      expect(folder.exitCode, 1);
      expect(folder.stderr, contains('not a regular file'));
      final missing = await run('cat $logs/missing');
      expect(missing.exitCode, 1);
      expect(missing.stdout, '');
    });

    test('the allowed files in /proc need no real path', () async {
      final result = await run('cat /proc/loadavg');
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, isNotEmpty);
    }, testOn: 'linux');
  }, skip: _realpathSkip());
}

/// Skips the tests that need `realpath -e` of coreutils (older versions of
/// macOS have none).
Object _realpathSkip() {
  final result = Process.runSync('/bin/sh', ['-c', 'realpath -e -- /']);
  return result.exitCode == 0 ? false : 'no `realpath -e` on PATH';
}
