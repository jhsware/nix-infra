import 'dart:async';
import 'dart:io';

import 'package:nix_infra/cluster_node.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/secret_codec.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

/// Runs [body] and returns its value with the lines it printed.
Future<(T, List<String>)> capturePrints<T>(Future<T> Function() body) async {
  final printed = <String>[];
  final value = await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => printed.add(line),
    ),
  );
  return (value, printed);
}

void main() {
  late Directory project;
  late String key;
  final node = ClusterNode('worker001', '203.0.113.7', 1, 'my-key');
  const clusterSubstitutions = {'worker001.ipv4': '203.0.113.7'};

  setUp(() {
    project = Directory.systemTemp.createTempSync('deploy_apps_prepare_test_');
    Directory('${project.path}/nodes').createSync();
    key = generateFilesKey();
  });

  tearDown(() {
    // Files are mode 400; the folder is writable so they can be deleted.
    project.deleteSync(recursive: true);
  });

  void writeNodeConfig(String contents) =>
      File('${project.path}/nodes/worker001.nix').writeAsStringSync(contents);

  Future<AppDeployment> prepare() => prepareAppDeployment(
    project,
    node,
    configDir: project,
    secretsPwd: key,
    substitutions: clusterSubstitutions,
    nixExpressions: {
      'nix-store.trusted-public-keys': trustedKeysExpression(['cache-1:AbC+/=']),
    },
    secretSubstitutions: clusterSubstitutions,
  );

  group('prepareAppDeployment', () {
    test(
      'substitutes the node config and loads the secrets it refers to',
      () async {
        await saveSecret(project, key, 'db-password', 'pw-1');
        await saveSecret(
          project,
          key,
          'api-url',
          'http://[%%worker001.ipv4%%]/',
        );
        await saveSecret(
          project,
          key,
          'github-netrc',
          'machine api.github.com login x-access-token password ghp_0',
        );
        writeNodeConfig('''
# nix-infra detects these [%%secrets/...%%] patterns and deploys the secrets
{
  host = "[%%localhost.hostname%%]"; # was [%%secrets/old-password%%]
  db = "[%%secrets/db-password%%]";
  celery = "[%%secrets/db-password%%]";
  api = "[%%secrets/api-url%%]";
  netrc = [ "[%%secrets.netrc/github-netrc%%]" ];
  missing = "[%%secrets/missing%%]";
  keys = [%%nix-store.trusted-public-keys%%];
}
''');

        final (deployment, printed) = await capturePrints(prepare);

        expect(deployment.nodeConfig, '''
# nix-infra detects these [%%secrets/...%%] patterns and deploys the secrets
{
  host = "worker001"; # was [%%secrets/old-password%%]
  db = "db-password";
  celery = "db-password";
  api = "api-url";
  netrc = [ "github-netrc" ];
  missing = "missing";
  keys = [ "cache-1:AbC+/=" ];
}
''');
        expect(deployment.expectedSecrets, [
          'db-password',
          'api-url',
          'github-netrc',
          'missing',
        ]);
        expect(deployment.expectedNetrcSecrets, ['github-netrc']);
        expect(deployment.secrets.keys, [
          'db-password',
          'api-url',
          'github-netrc',
        ]);
        expect(deployment.secrets['db-password'], 'pw-1');
        expect(deployment.secrets['api-url'], 'http://203.0.113.7/');
        expect(
          printed.join('\n'),
          allOf(
            contains("WARNING! Secret 'missing' not found in secrets directory"),
            contains("secrets store --name='missing' --secret-file=<file>"),
          ),
        );
      },
    );

    test('the hint for a missing secret quotes its name for the shell',
        () async {
      writeNodeConfig('''{ a = "[%%secrets/it's; id%%]"; }''');
      final (_, printed) = await capturePrints(prepare);
      expect(
        printed.join('\n'),
        contains(r"--name='it'\''s; id' --secret-file=<file>"),
      );
    });

    test('a value that is unsafe in Nix code throws, naming the file',
        () async {
      // Without an overlay address, localhost.overlayIp is a text.
      writeNodeConfig('{ a = [%%localhost.overlayIp%%]; }');
      await expectLater(
        prepare(),
        throwsA(
          isA<UnsafeValueException>().having(
            (e) => '$e',
            'text',
            allOf(
              contains('[%%localhost.overlayIp%%] in '),
              contains('nodes/worker001.nix'),
              contains('"-- overlayIp not found in etcd --"'),
            ),
          ),
        ),
      );
    });

    test('without a node config the secrets are unknown, with a warning',
        () async {
      final (deployment, printed) = await capturePrints(prepare);
      expect(deployment.nodeConfig, isNull);
      expect(deployment.expectedSecrets, isNull);
      expect(deployment.secrets, isEmpty);
      expect(
        printed.single,
        '- WARNING! The configuration of worker001 does not exist: '
        '${project.path}/nodes/worker001.nix. No secret is deployed to the '
        'node, and none is removed from it.',
      );
    });

    test('a node config without secrets has an empty list', () async {
      writeNodeConfig('{ }');
      final (deployment, printed) = await capturePrints(prepare);
      expect(deployment.expectedSecrets, isEmpty);
      expect(printed, isEmpty);
    });

    test(
      'an invalid secret name outside a comment throws, naming the file',
      () async {
        writeNodeConfig('{ a = "[%%secrets/.hidden%%]"; }');
        await expectLater(
          prepare(),
          throwsA(
            isA<InvalidSecretName>()
                .having((e) => e.name, 'name', '.hidden')
                .having(
                  (e) => e.source,
                  'source',
                  endsWith('nodes/worker001.nix'),
                ),
          ),
        );
      },
    );

    test('a secret that cannot be read throws', () async {
      await saveSecret(project, generateFilesKey(), 'db-password', 'pw-1');
      writeNodeConfig('{ db = "[%%secrets/db-password%%]"; }');
      await expectLater(
        capturePrints(prepare),
        throwsA(isA<SecretKeyMismatch>()),
      );
    });
  });

  group('prepareAppDeployments', () {
    // The overlay addresses are read from etcd001 over SSH. It does not
    // exist here, so a test that gets that far prints that it waits for it.
    final etcd = ClusterNode('etcd001', '127.0.0.1', 2, 'my-key');

    Future<List<AppDeployment>> prepareAll({
      bool overlayNetwork = true,
      bool requireSecrets = false,
    }) =>
        prepareAppDeployments(project, [etcd, node], [node],
            secretsPwd: key,
            overlayNetwork: overlayNetwork,
            requireSecrets: requireSecrets);

    /// The error of [body], and the lines it printed.
    Future<(Object?, List<String>)> failure(Future<Object?> Function() body) =>
        capturePrints(() async {
          try {
            await body();
            return null;
          } catch (error) {
            return error;
          }
        });

    test('a missing secret stops before the first remote command', () async {
      await saveSecret(project, key, 'there', 'pw-1');
      writeNodeConfig('{ a = "[%%secrets/there%%]"; '
          'b = "[%%secrets/gone-1%%]"; c = "[%%secrets.netrc/gone-2%%]"; '
          'ip = "[%%etcd001.overlayIp%%]"; }');
      final (error, printed) =
          await failure(() => prepareAll(requireSecrets: true));
      expect(
        '$error',
        allOf(
          contains('The secrets folder has no "gone-1", "gone-2", which '
              '${project.path}/nodes/worker001.nix refers to.'),
          contains('nix-infra secrets store'),
          isNot(contains('there"')),
          isNot(contains('pw-1')),
        ),
      );
      expect(printed, isEmpty);
    });

    test('an unreadable secret stops before the first remote command',
        () async {
      await saveSecret(project, generateFilesKey(), 'db-password', 'pw-1');
      writeNodeConfig('{ db = "[%%secrets/db-password%%]"; }');
      final (error, printed) = await failure(prepareAll);
      expect(error, isA<SecretKeyMismatch>());
      expect(printed.single,
          startsWith("- ERROR! Secret 'db-password' could not be read: "));
    });

    test('an invalid secret name stops before the first remote command',
        () async {
      writeNodeConfig('{ a = "[%%secrets/.hidden%%]"; }');
      final (error, printed) = await failure(prepareAll);
      expect(error, isA<InvalidSecretName>());
      expect(printed, isEmpty);
    });

    test('without an overlay network nothing is contacted', () async {
      await saveSecret(project, key, 'url', 'http://[%%etcd001.ipv4%%]/');
      writeNodeConfig('{ a = "[%%secrets/url%%] [%%worker001.ipv4%%]"; }');
      final (deployments, printed) = await capturePrints(
          () => prepareAll(overlayNetwork: false, requireSecrets: true));
      expect(deployments.single.nodeConfig, '{ a = "url 203.0.113.7"; }');
      expect(deployments.single.expectedSecrets, ['url']);
      expect(deployments.single.secrets, {'url': 'http://127.0.0.1/'});
      expect(printed, isEmpty);
    });

    test('without requireSecrets a missing secret is a warning', () async {
      writeNodeConfig('{ a = "[%%secrets/gone%%]"; }');
      final (deployments, printed) =
          await capturePrints(() => prepareAll(overlayNetwork: false));
      expect(deployments.single.expectedSecrets, ['gone']);
      expect(deployments.single.secrets, isEmpty);
      expect(printed.join('\n'), contains("Secret 'gone' not found"));
    });
  });

  test('loadSecretsForDeploy reads each name once and changes no value',
      () async {
    const value = 'see [%%secrets/b%%] on [%%worker001.ipv4%%]';
    await saveSecret(project, key, 'a', value);

    final (secrets, printed) = await capturePrints(
      () => loadSecretsForDeploy(
        project,
        key,
        ['a', 'a', 'missing', 'missing'],
        nodeName: 'worker001',
      ),
    );

    expect(secrets, {'a': value});
    expect(
      printed.where((line) => line.contains("Secret 'missing' not found")),
      hasLength(1),
    );
  });
}
