// The facts of a node (lib/node_facts.dart) and the base NixOS files
// rendered from them. No SSH: nodeFactsScript runs in a temporary folder,
// with its marker moved there and `uname` and `nixos-version` as fakes on
// PATH.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/node_facts.dart';
import 'package:nix_infra/types.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

Matcher throwsFormat(String text) => throwsA(
    isA<FormatException>().having((e) => e.message, 'message', contains(text)));

void main() {
  group('nixSystemFromUname', () {
    test('the supported machine types', () {
      expect(nixSystemFromUname('x86_64'), 'x86_64-linux');
      expect(nixSystemFromUname('aarch64'), 'aarch64-linux');
      expect(nixSystemFromUname('arm64'), 'aarch64-linux');
    });

    test('another machine type throws and is named', () {
      expect(() => nixSystemFromUname('riscv64'), throwsFormat('"riscv64"'));
      expect(() => nixSystemFromUname(''), throwsFormat('""'));
    });
  });

  group('majorNixosVersion', () {
    test('the first two components', () {
      expect(majorNixosVersion('26.05.20260630.b6018f8 (Yarara)'), '26.05');
      expect(majorNixosVersion('25.11.1234.abcdef (Xantusia)\n'), '25.11');
    });

    test('other output throws and is quoted', () {
      expect(() => majorNixosVersion(''), throwsFormat('""'));
      expect(() => majorNixosVersion('garbage'), throwsFormat('"garbage"'));
      expect(() => majorNixosVersion('26.05pre-git (Yarara)'),
          throwsFormat('"26.05pre-git (Yarara)"'));
    });
  });

  group('parseNodeFacts', () {
    const output = 'aarch64\n26.05.20260630.b6018f8 (Yarara)\n25.11';

    test('with and without a trailing newline', () {
      for (final text in [output, '$output\n']) {
        final facts = parseNodeFacts(text);
        expect(facts.hwArch, 'aarch64-linux');
        expect(facts.runningVersion, '26.05');
        expect(facts.stateVersion, '25.11');
      }
    });

    test('a bad marker throws and the file is named', () {
      const twoLines = 'x86_64\n26.05.1.a (Yarara)\n';
      for (final marker in ['', '\n', '25.11.1\n', 'x\n', '25.11\n24.11\n']) {
        expect(() => parseNodeFacts('$twoLines$marker'),
            throwsFormat(stateVersionMarker),
            reason: 'marker: "$marker"');
      }
    });

    test('missing lines throw', () {
      expect(() => parseNodeFacts(''), throwsFormat('machine type'));
      expect(() => parseNodeFacts('x86_64\n'), throwsFormat('nixos-version'));
    });
  });

  group('in a temporary folder', () {
    late Directory dir;

    String inDir(String name) => path.join(dir.path, name);

    setUp(() => dir = Directory.systemTemp.createTempSync('nix_infra_facts_'));
    tearDown(() => dir.deleteSync(recursive: true));

    group('nodeFactsScript', () {
      void fakeTool(String name, String body) {
        final file = File(inDir('bin/$name'))
          ..createSync(recursive: true)
          ..writeAsStringSync('#!/bin/sh\n$body\n');
        expect(Process.runSync('chmod', ['700', file.path]).exitCode, 0);
      }

      File marker() => File(inDir('state/nix-infra/state-version'));

      void node({String machine = 'x86_64', required String version}) {
        fakeTool('uname', 'echo $machine');
        fakeTool('nixos-version', 'echo "$version"');
      }

      ProcessResult run() {
        final script =
            nodeFactsScript.replaceAll(stateVersionMarker, marker().path);
        // Nothing outside the temporary folder may be written.
        expect(script, isNot(contains('/var/lib')));
        return Process.runSync('bash', ['-c', script], environment: {
          'PATH': '${inDir('bin')}:${Platform.environment['PATH']}',
        });
      }

      test('writes the running release once and keeps it after an upgrade', () {
        node(version: '25.11.20260630.b6018f8 (Xantusia)');
        var result = run();
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(marker().readAsStringSync(), '25.11\n');
        expect(parseNodeFacts('${result.stdout}').stateVersion, '25.11');

        node(version: '26.05.20260701.abcdef0 (Yarara)');
        result = run();
        final facts = parseNodeFacts('${result.stdout}');
        expect(facts.runningVersion, '26.05');
        expect(facts.stateVersion, '25.11');
        expect(marker().readAsStringSync(), '25.11\n');
      });

      test('never overwrites a marker with other content', () {
        node(version: '26.05.1.a (Yarara)');
        marker()
          ..createSync(recursive: true)
          ..writeAsStringSync('oops\n');
        final result = run();
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(marker().readAsStringSync(), 'oops\n');
        expect(
            () => parseNodeFacts('${result.stdout}'), throwsFormat('"oops"'));
      });

      test('an unsupported machine or version: an error and no marker', () {
        node(machine: 'riscv64', version: '26.05.1.a (Yarara)');
        expect(() => parseNodeFacts('${run().stdout}'),
            throwsFormat('"riscv64"'));
        expect(marker().existsSync(), isFalse);

        node(version: 'garbage');
        expect(() => parseNodeFacts('${run().stdout}'),
            throwsFormat('"garbage"'));
        expect(marker().existsSync(), isFalse);
      });

      test('fails when nixos-version fails, without a marker', () {
        node(version: '');
        fakeTool('nixos-version', 'exit 7');
        expect(run().exitCode, 7);
        expect(marker().existsSync(), isFalse);
      });
    });

    group('renderBaseNixFiles', () {
      const configurationPath = '/etc/nixos/configuration.nix';
      const flakePath = '/etc/nixos/flake.nix';
      const facts = NodeFacts(
          hwArch: 'aarch64-linux',
          runningVersion: '25.11',
          stateVersion: '24.11');

      const configuration = '''
# Placeholders in comments stay: [%%nixVersion%%] [%%nodeName%%]
{ ... }: let nixVersion = "[%%nixVersion%%]"; in {
  networking.hostName = "[%%nodeName%%]"; # åäö
  system.stateVersion = nixVersion;
  users.users.root.openssh.authorizedKeys.keys = [ "[%%sshKey%%]" ];
  environment.etc.unknown.text = "[%%unknown%%]";
}''';
      const flake = '''
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-[%%nixVersion%%]";
  outputs = { nixpkgs, ... }: {
    nixosConfigurations."[%%nodeName%%]" = nixpkgs.lib.nixosSystem {
      system = "[%%hwArch%%]";
    };
  };
}
''';

      late ClusterNode node;

      Future<Map<String, String>> render(String configuration) {
        File(inDir('configuration.nix')).writeAsStringSync(configuration);
        File(inDir('flake.nix')).writeAsStringSync(flake);
        return renderBaseNixFiles(dir, node, nixVersion: '26.05', facts: facts);
      }

      setUp(() {
        node = ClusterNode('web-1', '127.0.0.1', 1, 'test-key');
        for (final (name, text) in [
          ('test-key', 'not read'),
          ('test-key.pub', 'ssh-ed25519 AAAA test\n'),
        ]) {
          File(inDir('ssh/$name'))
            ..createSync(recursive: true)
            ..writeAsStringSync(text);
        }
      });

      test('a template without stateVersion renders as before', () async {
        final files = await render(configuration);
        expect(files.keys, [configurationPath, flakePath]);
        // The substitution that sftpSend did before renderBaseNixFiles.
        expect(
            files[configurationPath],
            substitute(
                configuration,
                {
                  'sshKey': 'ssh-ed25519 AAAA test',
                  'nodeName': 'web-1',
                  'nixVersion': '26.05',
                },
                skipNixComments: true));
        expect(files[configurationPath], '''
# Placeholders in comments stay: [%%nixVersion%%] [%%nodeName%%]
{ ... }: let nixVersion = "26.05"; in {
  networking.hostName = "web-1"; # åäö
  system.stateVersion = nixVersion;
  users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAA test" ];
  environment.etc.unknown.text = "[%%unknown%%]";
}''');
      });

      test('a template with stateVersion gets the marker value', () async {
        final files = await render(configuration.replaceFirst(
            'stateVersion = nixVersion;',
            'stateVersion = "[%%stateVersion%%]";'));
        expect(files[configurationPath],
            contains('system.stateVersion = "24.11";'));
        expect(files[configurationPath], contains('nixVersion = "26.05";'));
      });

      test('flake.nix gets the machine type of the node', () async {
        final files = await render(configuration);
        expect(
            files[flakePath],
            flake
                .replaceAll('[%%nixVersion%%]', '26.05')
                .replaceAll('[%%nodeName%%]', 'web-1')
                .replaceAll('[%%hwArch%%]', 'aarch64-linux'));
      });
    });
  });
}
