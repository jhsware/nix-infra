// Every value in a command for a node reaches its program as one argument,
// also when the shell would do something with it. The commands run in a local
// shell, with programs of the node replaced by scripts that print their
// arguments.
//
// The commands of the registry are in docker_registry_test.dart, and those of
// `action` against a local `sshd` in ssh_exit_status_test.dart.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/action_script.dart';
import 'package:nix_infra/cluster_node.dart';
import 'package:nix_infra/etcd_command.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// A value that is a command would make the file `ran` in the current folder.
const _values = [
  'a b',
  "a'b",
  r'$(touch ran)',
  '`touch ran`',
  'a;touch ran',
  'a"b',
  r'a\b',
  '-n & * > ran',
];

final _ctrlNode = ClusterNode('etcd001', '192.0.2.1', 1, 'test-key');

ClusterNode _node(String name) => ClusterNode(name, '192.0.2.2', 2, 'test-key');

void main() {
  late Directory dir;
  late String bin;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nix_infra_escaping_');
    bin = path.join(dir.path, 'bin');
  });
  tearDown(() {
    final ran = File(path.join(dir.path, 'ran')).existsSync();
    dir.deleteSync(recursive: true);
    expect(ran, isFalse, reason: 'a value was run as a command');
  });

  /// Writes an executable [script] to [file].
  void writeScript(String file, String script) {
    File(file)
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\n$script\n');
    expect(Process.runSync('chmod', ['755', file]).exitCode, 0);
  }

  /// Runs [command] with [shell] and returns what it wrote to stdout.
  String run(String command, {String shell = '/bin/sh'}) {
    final result = Process.runSync(shell, ['-c', command],
        workingDirectory: dir.path,
        environment: {'PATH': '$bin:/usr/bin:/bin'},
        includeParentEnvironment: false);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    return result.stdout as String;
  }

  /// Runs [command] with [programs] replaced, and returns the words (the
  /// program and its arguments) of each call of one of them.
  List<List<String>> calls(String command, List<String> programs) {
    for (final program in programs) {
      writeScript(path.join(bin, program),
          "printf '%s\\001' $program \"\$@\"; printf '\\002'");
    }
    return [
      for (final call in run(command).split('\x02'))
        if (call.trim().isNotEmpty)
          call.trimLeft().split('\x01')..removeLast(),
    ];
  }

  for (final value in _values) {
    group('the value $value', () {
      test('in etcdctl commands', () {
        expect(calls(etcdctlCommand(value, ['put', value, value]), ['etcdctl']),
            [
              ['etcdctl', 'put', value, value]
            ]);

        // The certificate of the node.
        writeScript(path.join(bin, 'etcdctl'),
            'printf "%s\\n" "\$ETCDCTL_CERT" "\$ETCDCTL_KEY"');
        expect(run(etcdctlCommand(value, ['get'])),
            '/root/certs/$value-client-tls.cert.pem\n'
            '/root/certs/$value-client-tls.key.pem\n');
      });

      test('in the commands for nodes in etcd', () {
        const endpoint = '--endpoints=https://192.0.2.1:2379';
        final register = calls(
            registerNodeCommand(_node(value),
                ctrlNode: _ctrlNode, services: [value]),
            ['etcdctl']).single;
        expect(register.take(4),
            ['etcdctl', endpoint, 'put', '/cluster/nodes/$value']);
        expect(register, hasLength(5));
        final escaped = value.replaceAllMapped(
            RegExp(r'["\\]'), (match) => '\\${match[0]}');
        expect(
            register.last,
            '{"name":"$escaped","ipv4":"192.0.2.2",'
            '"services":["$escaped"]}');

        expect(
            calls(unregisterNodeScript(_node(value), ctrlNode: _ctrlNode),
                ['etcdctl', 'systemctl']),
            [
              ['etcdctl', endpoint, 'del', '/cluster/nodes/$value'],
              ['systemctl', 'stop', 'flannel'],
            ]);

        final ctrlNode = ClusterNode(value, '192.0.2.1', 1, 'test-key');
        expect(calls(overlaySubnetsCommand(ctrlNode), ['etcdctl']), [
          [
            'etcdctl', endpoint, 'get', '--prefix', //
            '/coreos.com/network/subnets',
          ]
        ]);
      });

      test('in the commands for secrets', () {
        expect(calls(encryptSecretCommand(value), ['systemd-creds']), [
          ['systemd-creds', 'encrypt', '-', '/root/secrets/$value']
        ]);
        final decrypt = buildNetrcDecryptCommands([value, 'other'])
            .replaceAll('/run/keys/combined-netrc', '/dev/stdout');
        expect(calls(decrypt, ['systemd-creds']), [
          ['systemd-creds', 'decrypt', '/root/secrets/$value', '-'],
          ['systemd-creds', 'decrypt', '/root/secrets/other', '-'],
        ]);
      });

      test('in the commands of an action', () {
        final folder = path.join(dir.path, value);
        run(createActionFolderCommand(folder));
        File(path.join(folder, 'env')).writeAsStringSync(
            actionEnvFile([(name: 'VALUE', value: value)]));
        File(path.join(folder, 'action.sh'))
            .writeAsStringSync('printf "%s\\n" "\$VALUE" "\$@"\n');
        expect(run(runActionCommand(folder, [value, 'x'])),
            '$value\n$value\nx\n');
        expect(File(path.join(folder, 'env')).existsSync(), isFalse);
        run(removeActionFolderCommand(folder));
        expect(Directory(folder).existsSync(), isFalse);
      });

      test('in the install script', () {
        String local(String name) => path.join(dir.path, name);
        writeScript(path.join(bin, 'curl'),
            'printf "%s\\n" "\$@" >curl-args\n'
            'echo \'echo "infect <\$NIX_CHANNEL> <\$PROVIDER>"\'');
        writeScript(path.join(bin, 'lsblk'), 'echo sda 10G disk');
        writeScript(path.join(bin, 'efibootmgr'), r"echo 'Boot0001 a/b & \1'");
        writeScript(path.join(bin, 'sleep'), '');
        writeScript(path.join(bin, 'reboot'), 'echo reboot');
        writeScript(local('system/bin/switch-to-configuration'), '');
        writeScript(local('system/sw/bin/nix-collect-garbage'), '');
        for (final file in [
          'efi/x', 'etc/x', 'root/configuration.nix', //
          'boot/grub/grub.cfg', 'boot/EFI/BOOT/BOOTX64.EFI',
        ]) {
          File(local(file))
            ..createSync(recursive: true)
            ..writeAsStringSync('NixOS\n');
        }

        final script = buildInstallScript(_node(value),
                nixVersion: value,
                mutation: value,
                infectProvider: 'hetznercloud')
            .replaceAll('/sys/firmware/efi', local('efi'))
            .replaceAll('/nix/var/nix/profiles/system', local('system'))
            .replaceAll('/etc/nixos', local('etc'))
            .replaceAll('/root/', '${local('root')}/')
            .replaceAll(RegExp(r' /boot(?=[ /])'), ' ${local('boot')}');
        final output = run(script, shell: '/bin/bash').trimRight().split('\n');

        expect(output, [
          'NIX_INFRA_FACT $value: boot_mode=EFI',
          startsWith('NIX_INFRA_FACT $value: disks=sda 10G disk'),
          'NIX_INFRA_FACT $value: efi Boot0001 a/b & \\1',
          'mute=on',
          'infect <nixos-$value> <hetznercloud>',
          'NIX_INFRA_OK $value',
          'reboot',
        ]);
        expect(
            File(local('curl-args')).readAsLinesSync().last,
            'https://raw.githubusercontent.com/jhsware/nixos-infect/'
            'refs/heads/ki-dev/mutations/$value');
        expect(File(local('etc/configuration.nix')).existsSync(), isTrue);
      });
    });
  }

  test('the install script without a mutation and without a provider', () {
    final script = buildInstallScript(_node('web-1'), nixVersion: '26.05');
    expect(
        script,
        contains("curl -fsS 'https://raw.githubusercontent.com/jhsware/"
            "nixos-infect/refs/heads/master/nixos-infect' | NO_DAEMON=true "
            'NO_REBOOT=true NIX_CHANNEL="\$CHANNEL" bash -x 2>/dev/null ||'));
    expect(script, contains("\nNODE='web-1'\nCHANNEL='nixos-26.05'\n"));
  });

  test('an address that is not an address is refused', () {
    final node = ClusterNode('n', '192.0.2.1;id', 1, 'test-key');
    expect(() => etcdEndpointOption(node), throwsA(isA<Exception>()));
  });
}
