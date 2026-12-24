// What `provision` does with existing machines: lib/provision_plan.dart.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/provision_plan.dart';
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

void main() {
  group('parseOsRelease', () {
    test('NixOS', () {
      final system = parseOsRelease('ANSI_COLOR="0;38;2;126;186;228"\n'
          'ID=nixos\nID_LIKE=""\nNAME=NixOS\n'
          'PRETTY_NAME="NixOS 25.11 (Xantusia)"\n');
      expect(system.kind, SystemKind.nixos);
      expect(system.label, '"NixOS 25.11 (Xantusia)"');
    });

    test('a system that is built with NixOS under another name', () {
      expect(parseOsRelease('ID=myos\nID_LIKE="nixos"\n').kind,
          SystemKind.nixos);
    });

    test('other systems, with and without quotes', () {
      final ubuntu = parseOsRelease('PRETTY_NAME="Ubuntu 22.04.5 LTS"\n'
          'NAME="Ubuntu"\nID=ubuntu\nID_LIKE=debian\n');
      expect(ubuntu.kind, SystemKind.other);
      expect(ubuntu.label, '"Ubuntu 22.04.5 LTS"');
      // These counted as NixOS when `uname -v` was searched for "Ubuntu".
      expect(parseOsRelease('ID="rocky"\nID_LIKE="rhel centos fedora"').kind,
          SystemKind.other);
      expect(parseOsRelease("ID='debian'").label, '"debian"');
    });

    test('nixos in another field is not NixOS', () {
      expect(parseOsRelease('ID=debian\nNAME=nixos\n#ID=nixos').kind,
          SystemKind.other);
    });

    test('without an ID it is unknown', () {
      for (final text in ['', 'NAME=NixOS', 'ID=', 'ID=""', 'nonsense']) {
        expect(parseOsRelease(text).kind, SystemKind.unknown, reason: text);
      }
    });

    test('the label has no control characters', () {
      expect(parseOsRelease('ID=x\nPRETTY_NAME="a\x1b[31mb"').label,
          r'"a\u001b[31mb"');
      expect(NodeSystem.unknown('a\n b\x1b[31m').label,
          'unknown system (a b [31m)');
    });
  });

  test('provisionAction', () {
    // (system, --reinstall, --batch) -> action
    const expected = {
      (null, false, false): ProvisionAction.create,
      (null, false, true): ProvisionAction.create,
      (null, true, false): ProvisionAction.create,
      (null, true, true): ProvisionAction.create,
      (SystemKind.nixos, false, false): ProvisionAction.refuse,
      (SystemKind.nixos, false, true): ProvisionAction.refuse,
      (SystemKind.nixos, true, false): ProvisionAction.ask,
      (SystemKind.nixos, true, true): ProvisionAction.install,
      (SystemKind.other, false, false): ProvisionAction.ask,
      (SystemKind.other, false, true): ProvisionAction.install,
      (SystemKind.other, true, false): ProvisionAction.ask,
      (SystemKind.other, true, true): ProvisionAction.install,
      (SystemKind.unknown, false, false): ProvisionAction.ask,
      (SystemKind.unknown, false, true): ProvisionAction.refuse,
      (SystemKind.unknown, true, false): ProvisionAction.ask,
      (SystemKind.unknown, true, true): ProvisionAction.refuse,
    };
    for (final MapEntry(key: (system, reinstall, batch), value: action)
        in expected.entries) {
      expect(provisionAction(system, reinstall: reinstall, batch: batch),
          action,
          reason: '$system, reinstall: $reinstall, batch: $batch');
    }
  });

  group('provisionRefusal', () {
    final systems = [
      (ClusterNode('new', '192.0.2.1', 1, 'k'), parseOsRelease('ID=ubuntu')),
      (ClusterNode('runs', '192.0.2.2', 2, 'k'), parseOsRelease('ID=nixos')),
      (ClusterNode('off', '192.0.2.3', 3, 'k'), NodeSystem.unknown('timeout')),
    ];

    test('names the machines that run NixOS, also with --batch', () {
      for (final batch in [false, true]) {
        expect(
            provisionRefusal(systems, reinstall: false, batch: batch),
            allOf(
                contains('run NixOS already: runs (192.0.2.2).'),
                contains('--reinstall'),
                contains('rebuild the server with Ubuntu'),
                isNot(contains('new (')),
                batch
                    ? contains('off (192.0.2.3): unknown system (timeout)')
                    : isNot(contains('off ('))));
      }
    });

    test('--reinstall goes on', () {
      expect(provisionRefusal(systems, reinstall: true, batch: false), isNull);
      expect(provisionRefusal(systems.take(2), reinstall: true, batch: true),
          isNull);
    });
  });

  group('readNodeSystem against a local sshd', () {
    late Directory tools;
    late SshdKeyFileTestEnv env;
    late ClusterNode node;

    setUpAll(() async {
      // A `cat` that prints the text of the test for /etc/os-release.
      tools = Directory.systemTemp.createTempSync('nix_infra_tools_');
      final cat = File('${tools.path}/cat')
        ..writeAsStringSync('#!/bin/sh\n'
            '[ "\$1" = /etc/os-release ] && exec /bin/cat '
            '"${tools.path}/os-release"\n');
      Process.runSync('chmod', ['755', cat.path]);
      env = await SshdKeyFileTestEnv.start(
          commandPath: '${tools.path}:/usr/bin:/bin:/usr/sbin:/sbin');
      node = ClusterNode('local', '127.0.0.1', 1, 'test-key')
        ..username = env.user;
    });

    tearDownAll(() async {
      await env.stop();
      tools.deleteSync(recursive: true);
    });

    test('NixOS, another system, and no such file', () async {
      final osRelease = File('${tools.path}/os-release');
      Future<SystemKind> kind() async =>
          (await readNodeSystem(env.dir, node, port: env.port)).kind;

      osRelease.writeAsStringSync('ID=nixos\n');
      expect(await kind(), SystemKind.nixos);
      osRelease.writeAsStringSync('ID=ubuntu\n');
      expect(await kind(), SystemKind.other);
      osRelease.deleteSync();
      expect(await kind(), SystemKind.unknown);
    });
  }, skip: sshTestEnvSkip(SshdKeyFileTestEnv.tools));
}
