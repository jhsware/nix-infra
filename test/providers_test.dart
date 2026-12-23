import 'dart:convert';
import 'dart:io';
import 'package:dotenv/dotenv.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:nix_infra/provision.dart';
import 'package:nix_infra/ssh_agent.dart' show sshKeyFingerprint;
import 'package:nix_infra/types.dart';
import 'package:nix_infra/providers/providers.dart';

import 'support/fake_ssh_agent.dart' show fakeKeyBlob;

/// A mock cloud provider for testing hybrid server configurations.
/// Returns predefined IPs for known server names.
class MockCloudProvider implements InfrastructureProvider {
  final Map<String, String> _serverIps;

  MockCloudProvider(this._serverIps);

  @override
  String get providerName => 'Mock Cloud';

  @override
  bool get supportsCreateServer => true;

  @override
  bool get supportsAddSshKey => true;

  @override
  bool get supportsDestroyServer => true;

  @override
  bool get supportsPlacementGroups => false;

  @override
  Future<Iterable<ClusterNode>> getServers({List<String>? only}) async {
    var entries = _serverIps.entries;
    if (only != null) {
      entries = entries.where((e) => only.contains(e.key));
    }
    return entries.map((e) => ClusterNode(e.key, e.value, e.key.hashCode, 'mock-key'));
  }

  @override
  Future<void> createServer(String name, String machineType, String location, String sshKeyName, int? placementGroupId) async {}

  @override
  Future<void> destroyServer(int id) async {}

  @override
  Future<String?> getIpAddr(String name) async => _serverIps[name];

  @override
  Future<void> addSshKeyToCloudProvider(Directory workingDir, String keyName) async {}

  @override
  Future<void> removeSshKeyFromCloudProvider(Directory workingDir, String keyName) async {}
}
void main() {
  group('ClusterNode', () {
    test('getEffectiveSshKeyPath returns standard path when sshKeyPath is null', () {
      final node = ClusterNode('test-node', '192.168.1.1', 1, 'my-key');
      
      expect(
        node.getEffectiveSshKeyPath('/home/user/project'),
        equals('/home/user/project/ssh/my-key'),
      );
    });

    test('getEffectiveSshKeyPath returns absolute sshKeyPath directly', () {
      final node = ClusterNode(
        'test-node', 
        '192.168.1.1', 
        1, 
        'my-key',
        sshKeyPath: '/custom/path/to/key',
      );
      
      expect(
        node.getEffectiveSshKeyPath('/home/user/project'),
        equals('/custom/path/to/key'),
      );
    });

    test('getEffectiveSshKeyPath resolves relative sshKeyPath', () {
      final node = ClusterNode(
        'test-node', 
        '192.168.1.1', 
        1, 
        'my-key',
        sshKeyPath: './ssh/custom-key',
      );
      
      expect(
        node.getEffectiveSshKeyPath('/home/user/project'),
        equals('/home/user/project/ssh/custom-key'),
      );
    });

    test('getEffectiveSshKeyPath resolves relative sshKeyPath without dot prefix', () {
      final node = ClusterNode(
        'test-node', 
        '192.168.1.1', 
        1, 
        'my-key',
        sshKeyPath: 'keys/server-key',
      );
      
      expect(
        node.getEffectiveSshKeyPath('/home/user/project'),
        equals('/home/user/project/keys/server-key'),
      );
    });

    test('default username is root', () {
      final node = ClusterNode('test-node', '192.168.1.1', 1, 'my-key');
      expect(node.username, equals('root'));
    });

    test('username can be changed', () {
      final node = ClusterNode('test-node', '192.168.1.1', 1, 'my-key');
      node.username = 'admin';
      expect(node.username, equals('admin'));
    });
  });

  group('SelfHostedServerConfig', () {
    test('fromYaml parses minimal config', () {
      final yaml = {
        'ip': '192.168.1.10',
        'ssh_key': './ssh/server-key',
      };
      
      final config = SelfHostedServerConfig.fromYaml('test-server', yaml);
      
      expect(config.name, equals('test-server'));
      expect(config.ipAddr, equals('192.168.1.10'));
      expect(config.sshKeyPath, equals('./ssh/server-key'));
      expect(config.description, isNull);
      expect(config.username, isNull);
      expect(config.metadata, isNull);
    });

    test('fromYaml parses full config', () {
      final yaml = {
        'ip': '192.168.1.10',
        'ssh_key': '/absolute/path/to/key',
        'description': 'Primary web server',
        'username': 'admin',
        'metadata': {
          'location': 'rack-1',
          'environment': 'production',
        },
      };
      
      final config = SelfHostedServerConfig.fromYaml('web-server', yaml);
      
      expect(config.name, equals('web-server'));
      expect(config.ipAddr, equals('192.168.1.10'));
      expect(config.sshKeyPath, equals('/absolute/path/to/key'));
      expect(config.description, equals('Primary web server'));
      expect(config.username, equals('admin'));
      expect(config.metadata, isNotNull);
      expect(config.metadata!['location'], equals('rack-1'));
      expect(config.metadata!['environment'], equals('production'));
    });

    test('fromYaml parses config with provider field', () {
      final yaml = {
        'provider': 'hetzner',
        'ssh_key': './ssh/cloud-key',
        'description': 'Cloud managed server',
      };
      
      final config = SelfHostedServerConfig.fromYaml('cloud-server', yaml);
      
      expect(config.name, equals('cloud-server'));
      expect(config.ipAddr, isNull);
      expect(config.provider, equals('hetzner'));
      expect(config.sshKeyPath, equals('./ssh/cloud-key'));
      expect(config.description, equals('Cloud managed server'));
      expect(config.isCloudManaged, isTrue);
    });

    test('isCloudManaged returns false for static IP config', () {
      final yaml = {
        'ip': '192.168.1.10',
        'ssh_key': './ssh/key',
      };
      
      final config = SelfHostedServerConfig.fromYaml('static-server', yaml);
      expect(config.isCloudManaged, isFalse);
    });

    test('fromYaml parses vpn as profile name', () {
      final yaml = {
        'ip': '192.168.1.10',
        'ssh_key': './ssh/key',
        'vpn': 'office-wg',
      };

      final config = SelfHostedServerConfig.fromYaml('vpn-server', yaml);
      expect(config.vpn, equals('office-wg'));
    });

    test('fromYaml parses vpn boolean true as "default"', () {
      final yaml = {
        'ip': '192.168.1.10',
        'ssh_key': './ssh/key',
        'vpn': true,
      };

      final config = SelfHostedServerConfig.fromYaml('vpn-server', yaml);
      expect(config.vpn, equals('default'));
    });

    test('vpn is null when absent or false', () {
      final yamlAbsent = {
        'ip': '192.168.1.10',
        'ssh_key': './ssh/key',
      };
      expect(SelfHostedServerConfig.fromYaml('s1', yamlAbsent).vpn, isNull);

      final yamlFalse = {
        'ip': '192.168.1.10',
        'ssh_key': './ssh/key',
        'vpn': false,
      };
      expect(SelfHostedServerConfig.fromYaml('s2', yamlFalse).vpn, isNull);
    });
  });

  group('SelfHosting', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('nix-infra-test-');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('hasServersConfig returns false when no config exists', () async {
      expect(await SelfHosting.hasServersConfig(tempDir), isFalse);
    });

    test('hasServersConfig returns true when config exists', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('servers:\n  test: {ip: "1.1.1.1", ssh_key: "./ssh/key"}');
      
      expect(await SelfHosting.hasServersConfig(tempDir), isTrue);
    });

    test('load throws when servers.yaml is missing', () async {
      expect(
        () => SelfHosting.load(tempDir),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('servers.yaml not found'),
        )),
      );
    });

    test('load throws when servers key is missing', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('other_key: value');
      
      expect(
        () => SelfHosting.load(tempDir),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('must contain a "servers" key'),
        )),
      );
    });

    test('load throws when server has neither ip nor provider', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  test-server:
    ssh_key: ./ssh/key
''');
      
      expect(
        () => SelfHosting.load(tempDir),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('must have either "ip" or "provider"'),
        )),
      );
    });

    test('load throws when ssh_key is missing', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  test-server:
    ip: 192.168.1.10
''');
      
      expect(
        () => SelfHosting.load(tempDir),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('missing required field "ssh_key"'),
        )),
      );
    });

    test('load parses valid config', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  web-server-1:
    ip: 192.168.1.10
    ssh_key: ./ssh/web-server-1
    description: Primary web server
    username: admin
    
  db-server-1:
    ip: 192.168.1.20
    ssh_key: /absolute/path/to/db-key
    description: Primary database server
''');
      
      final provider = await SelfHosting.load(tempDir);
      
      expect(provider.providerName, equals('Self-Hosting'));
      expect(provider.supportsCreateServer, isFalse);
      expect(provider.supportsDestroyServer, isFalse);
      expect(provider.supportsPlacementGroups, isFalse);
      
      expect(provider.servers.length, equals(2));
      expect(provider.servers['web-server-1'], isNotNull);
      expect(provider.servers['db-server-1'], isNotNull);
    });

    test('getServers returns all servers', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server-1:
    ip: 192.168.1.10
    ssh_key: ./ssh/key1
  server-2:
    ip: 192.168.1.20
    ssh_key: ./ssh/key2
  server-3:
    ip: 192.168.1.30
    ssh_key: ./ssh/key3
''');
      
      final provider = await SelfHosting.load(tempDir);
      final servers = await provider.getServers();
      
      expect(servers.length, equals(3));
    });

    test('getServers propagates vpn to ClusterNode', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  vpn-server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key1
    vpn: office-wg
  public-server:
    ip: 192.168.1.20
    ssh_key: ./ssh/key2
''');

      final provider = await SelfHosting.load(tempDir);
      final servers = (await provider.getServers()).toList();

      final vpnServer = servers.firstWhere((s) => s.name == 'vpn-server');
      expect(vpnServer.vpn, equals('office-wg'));
      expect(vpnServer.requiresVpn, isTrue);

      final publicServer =
          servers.firstWhere((s) => s.name == 'public-server');
      expect(publicServer.vpn, isNull);
      expect(publicServer.requiresVpn, isFalse);
    });

    test('getServers filters by only parameter', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server-1:
    ip: 192.168.1.10
    ssh_key: ./ssh/key1
  server-2:
    ip: 192.168.1.20
    ssh_key: ./ssh/key2
  server-3:
    ip: 192.168.1.30
    ssh_key: ./ssh/key3
''');
      
      final provider = await SelfHosting.load(tempDir);
      final servers = await provider.getServers(only: ['server-1', 'server-3']);
      
      expect(servers.length, equals(2));
      expect(servers.map((s) => s.name).toSet(), equals({'server-1', 'server-3'}));
    });

    test('getServers sets username from config', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server-with-user:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
    username: admin
  server-default-user:
    ip: 192.168.1.20
    ssh_key: ./ssh/key2
''');
      
      final provider = await SelfHosting.load(tempDir);
      final servers = (await provider.getServers()).toList();
      
      final serverWithUser = servers.firstWhere((s) => s.name == 'server-with-user');
      final serverDefaultUser = servers.firstWhere((s) => s.name == 'server-default-user');
      
      expect(serverWithUser.username, equals('admin'));
      expect(serverDefaultUser.username, equals('root'));
    });

    test('getServers sets sshKeyPath from config', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server-relative:
    ip: 192.168.1.10
    ssh_key: ./ssh/my-key
  server-absolute:
    ip: 192.168.1.20
    ssh_key: /absolute/path/key
''');
      
      final provider = await SelfHosting.load(tempDir);
      final servers = (await provider.getServers()).toList();
      
      final serverRelative = servers.firstWhere((s) => s.name == 'server-relative');
      final serverAbsolute = servers.firstWhere((s) => s.name == 'server-absolute');
      
      expect(serverRelative.sshKeyPath, equals('./ssh/my-key'));
      expect(serverAbsolute.sshKeyPath, equals('/absolute/path/key'));
      
      // Test effective path resolution
      expect(
        serverRelative.getEffectiveSshKeyPath(tempDir.path),
        equals('${tempDir.path}/ssh/my-key'),
      );
      expect(
        serverAbsolute.getEffectiveSshKeyPath(tempDir.path),
        equals('/absolute/path/key'),
      );
    });

    test('getIpAddr returns correct IP', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  my-server:
    ip: 10.0.0.5
    ssh_key: ./ssh/key
''');
      
      final provider = await SelfHosting.load(tempDir);
      
      expect(await provider.getIpAddr('my-server'), equals('10.0.0.5'));
      expect(await provider.getIpAddr('non-existent'), isNull);
    });

    test('createServer throws UnsupportedError', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
''');
      
      final provider = await SelfHosting.load(tempDir);
      
      expect(
        () => provider.createServer('new-server', 'type', 'loc', 'key', null),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('destroyServer throws UnsupportedError', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
''');
      
      final provider = await SelfHosting.load(tempDir);
      
      expect(
        () => provider.destroyServer(123),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('getServerConfig returns config by name', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  my-server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
    description: Test server
''');
      
      final provider = await SelfHosting.load(tempDir);
      
      final config = provider.getServerConfig('my-server');
      expect(config, isNotNull);
      expect(config!.name, equals('my-server'));
      expect(config.description, equals('Test server'));
      
      expect(provider.getServerConfig('non-existent'), isNull);
    });

    Future<SelfHosting> load(String servers) async {
      await File('${tempDir.path}/servers.yaml').writeAsString(servers);
      return SelfHosting.load(tempDir);
    }

    Future<ClusterNode> loadOne({
      String name = 'web',
      String ip = '192.168.1.10',
      String more = '',
    }) async {
      final provider = await load(
          'servers:\n  $name:\n    ip: $ip\n    ssh_key: ./ssh/key\n$more');
      return (await provider.getServers()).single;
    }

    test('load accepts IP addresses and host names', () async {
      expect((await loadOne(ip: 'web-1.example.com')).ipAddr,
          'web-1.example.com');
      expect((await loadOne(ip: '"2001:db8::1"')).ipAddr, '2001:db8::1');
      expect((await loadOne(ip: '10.0.0.5')).ipAddr, '10.0.0.5');
    });

    test('load accepts a name with a space or a quote', () async {
      expect((await loadOne(name: '"my web"')).name, 'my web');
      expect((await loadOne(name: '"it\'s"')).name, "it's");
    });

    void refuses(String what, Future<Object?> Function() run, String text) {
      test('load refuses $what', () async {
        await expectLater(
            run(),
            throwsA(isA<Exception>().having(
                (e) => '$e',
                'message',
                allOf(contains(text),
                    isNot(matches(RegExp(r'[\x00-\x1F\x7F]')))))));
      });
    }

    refuses('a command in ip', () => loadOne(ip: '1.2.3.4; id'),
        'Server "web": ip "1.2.3.4; id": it is not an IP address');
    refuses('an option in ip', () => loadOne(ip: '-oProxyCommand=id'),
        'Server "web": ip ');
    refuses('a number in ip', () => loadOne(ip: '10'),
        'Server "web": ip must be text. Put it in quotes');
    refuses('a name with "/"', () => loadOne(name: '../web'),
        'Server "../web": name: ');
    refuses('a line break in the name', () => loadOne(name: r'"a\nb"'),
        r'Server "a\nb": name: ');
    refuses('a line break in username',
        () => loadOne(more: '    username: "a\\nb"\n'),
        r'Server "web": username "a\nb": it contains a control character');
    refuses('a number in username', () => loadOne(more: '    username: 7\n'),
        'Server "web": username must be text');
    refuses(
        'a line break in ssh_key',
        () => load(
            'servers:\n  web:\n    ip: 10.0.0.5\n    ssh_key: "a\\nb"\n'),
        'Server "web": ssh_key: it contains a control character');
    refuses('metadata that is not a map',
        () => loadOne(more: '    metadata: [a]\n'), 'Server "web": metadata ');
    refuses('a name that is not text', () => loadOne(name: '10'),
        'The server name "10" in servers.yaml must be text');
    refuses('a server without fields', () => load('servers:\n  web: x\n'),
        'Server "web": it must have fields');
    refuses('servers as a list', () => load('servers: [web]\n'),
        '"servers" in servers.yaml must hold');
    refuses('a file that is a list', () => load('- web\n'),
        'must contain a "servers" key');

    test('getReferencedCloudProviders names a server with a wrong type',
        () async {
      await File('${tempDir.path}/servers.yaml')
          .writeAsString('servers:\n  web:\n    provider: 7\n');
      await expectLater(
          SelfHosting.getReferencedCloudProviders(tempDir),
          throwsA(isA<Exception>().having((e) => '$e', 'message',
              contains('Server "web": provider must be text'))));
    });
  });

  group('ProviderType', () {
    test('enum values', () {
      expect(ProviderType.values, contains(ProviderType.hcloud));
      expect(ProviderType.values, contains(ProviderType.selfHosting));
    });
  });

  group('InfrastructureProvider interface', () {
    test('HetznerCloud implements InfrastructureProvider', () {
      final provider = HetznerCloud(token: 'test-token', sshKey: 'test-key');
      
      expect(provider, isA<InfrastructureProvider>());
      expect(provider.providerName, equals('Hetzner Cloud'));
      expect(provider.supportsCreateServer, isTrue);
      expect(provider.supportsDestroyServer, isTrue);
      expect(provider.supportsPlacementGroups, isTrue);
    });
  });

  group('ProviderOperations extension', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('nix-infra-test-');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('tryCreateServer returns false for SelfHosting', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
''');
      
      final provider = await SelfHosting.load(tempDir);
      
      final result = await provider.tryCreateServer(
        'new-server', 'type', 'loc', 'key', null,
      );
      
      expect(result, isFalse);
    });

    test('tryDestroyServer returns false for SelfHosting', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
''');
      
      final provider = await SelfHosting.load(tempDir);
      
      final result = await provider.tryDestroyServer(123);
      
      expect(result, isFalse);
    });
  });

  group('SelfHosting - hybrid cloud provider', () {
    late Directory tempDir;
    late MockCloudProvider mockCloud;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('nix-infra-test-');
      mockCloud = MockCloudProvider({
        'cloud-server-1': '10.0.1.100',
        'cloud-server-2': '10.0.1.200',
      });
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('load throws when server has both ip and provider', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  bad-server:
    ip: 192.168.1.10
    provider: hetzner
    ssh_key: ./ssh/key
''');
      
      expect(
        () => SelfHosting.load(tempDir, cloudProviders: {'hetzner': mockCloud}),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('cannot have both "ip" and "provider"'),
        )),
      );
    });

    test('load throws when cloud provider is not configured', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  cloud-server:
    provider: hetzner
    ssh_key: ./ssh/key
''');
      
      expect(
        () => SelfHosting.load(tempDir), // No cloud providers passed
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('not configured'),
        )),
      );
    });

    test('load succeeds with mixed config', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  cloud-server-1:
    provider: hetzner
    ssh_key: ./ssh/cloud-key
    description: Cloud managed server
  static-server:
    ip: 192.168.1.10
    ssh_key: ./ssh/static-key
    description: Static server
''');
      
      final provider = await SelfHosting.load(
        tempDir,
        cloudProviders: {'hetzner': mockCloud},
      );
      
      expect(provider.servers.length, equals(2));
      expect(provider.servers['cloud-server-1']!.isCloudManaged, isTrue);
      expect(provider.servers['static-server']!.isCloudManaged, isFalse);
    });

    test('load succeeds with all-provider config', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  cloud-server-1:
    provider: hetzner
    ssh_key: ./ssh/key1
  cloud-server-2:
    provider: hetzner
    ssh_key: ./ssh/key2
''');
      
      final provider = await SelfHosting.load(
        tempDir,
        cloudProviders: {'hetzner': mockCloud},
      );
      
      expect(provider.servers.length, equals(2));
      expect(provider.servers.values.every((s) => s.isCloudManaged), isTrue);
    });

    test('getServers resolves IPs from cloud provider', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  cloud-server-1:
    provider: hetzner
    ssh_key: ./ssh/cloud-key
  static-server:
    ip: 192.168.1.10
    ssh_key: ./ssh/static-key
''');
      
      final provider = await SelfHosting.load(
        tempDir,
        cloudProviders: {'hetzner': mockCloud},
      );
      final servers = (await provider.getServers()).toList();
      
      expect(servers.length, equals(2));
      
      final cloudServer = servers.firstWhere((s) => s.name == 'cloud-server-1');
      final staticServer = servers.firstWhere((s) => s.name == 'static-server');
      
      expect(cloudServer.ipAddr, equals('10.0.1.100'));
      expect(staticServer.ipAddr, equals('192.168.1.10'));
    });

    test('getServers throws when cloud server not found in provider', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  unknown-cloud-server:
    provider: hetzner
    ssh_key: ./ssh/key
''');
      
      final provider = await SelfHosting.load(
        tempDir,
        cloudProviders: {'hetzner': mockCloud},
      );
      
      expect(
        () => provider.getServers(),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('not found in hetzner'),
        )),
      );
    });

    test('getIpAddr delegates to cloud provider for cloud-managed servers', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  cloud-server-1:
    provider: hetzner
    ssh_key: ./ssh/key
  static-server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
''');
      
      final provider = await SelfHosting.load(
        tempDir,
        cloudProviders: {'hetzner': mockCloud},
      );
      
      // Cloud-managed server - delegates to mock provider
      expect(await provider.getIpAddr('cloud-server-1'), equals('10.0.1.100'));
      
      // Static server - returns stored IP
      expect(await provider.getIpAddr('static-server'), equals('192.168.1.10'));
      
      // Non-existent server
      expect(await provider.getIpAddr('non-existent'), isNull);
    });

    test('getServers with only parameter works for mixed config', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  cloud-server-1:
    provider: hetzner
    ssh_key: ./ssh/key1
  cloud-server-2:
    provider: hetzner
    ssh_key: ./ssh/key2
  static-server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key3
''');
      
      final provider = await SelfHosting.load(
        tempDir,
        cloudProviders: {'hetzner': mockCloud},
      );
      final servers = (await provider.getServers(only: ['cloud-server-1', 'static-server'])).toList();
      
      expect(servers.length, equals(2));
      expect(servers.map((s) => s.name).toSet(), equals({'cloud-server-1', 'static-server'}));
    });
  });

  group('SelfHosting - getReferencedCloudProviders', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('nix-infra-test-');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('returns empty set when no servers.yaml exists', () async {
      final providers = await SelfHosting.getReferencedCloudProviders(tempDir);
      expect(providers, isEmpty);
    });

    test('returns empty set when no cloud providers referenced', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  server-1:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
''');
      
      final providers = await SelfHosting.getReferencedCloudProviders(tempDir);
      expect(providers, isEmpty);
    });

    test('returns referenced cloud providers', () async {
      final configFile = File('${tempDir.path}/servers.yaml');
      await configFile.writeAsString('''
servers:
  cloud-server:
    provider: hetzner
    ssh_key: ./ssh/key
  static-server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
''');
      
      final providers = await SelfHosting.getReferencedCloudProviders(tempDir);
      expect(providers, equals({'hetzner'}));
    });
  });

  group('Key files - SelfHosting', () {
    late Directory tempDir;
    late MockCloudProvider mockCloud;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('nix-infra-test-');
      mockCloud = MockCloudProvider({'cloud-server-1': '10.0.1.100'});
      await File('${tempDir.path}/servers.yaml').writeAsString('''
servers:
  static-server:
    ip: 192.168.1.10
    ssh_key: ./ssh/static-key
  other-server:
    ip: 192.168.1.20
    ssh_key: /opt/keys/other-key
  cloud-server-1:
    provider: hetzner
    ssh_key: ./ssh/cloud-key
''');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('every node keeps its ssh_key of servers.yaml', () async {
      final provider = await SelfHosting.load(
        tempDir,
        cloudProviders: {'hetzner': mockCloud},
      );
      final nodes = {
        for (final n in await provider.getServers()) n.name: n,
      };

      expect(nodes['static-server']!.sshKeyPath, equals('./ssh/static-key'));
      expect(nodes['other-server']!.sshKeyPath, equals('/opt/keys/other-key'));
      expect(nodes['cloud-server-1']!.sshKeyPath, equals('./ssh/cloud-key'));
      expect(nodes['static-server']!.getEffectiveSshKeyPath(tempDir.path),
          equals('${tempDir.path}/ssh/static-key'));
      expect(nodes['other-server']!.getEffectiveSshKeyPath(tempDir.path),
          equals('/opt/keys/other-key'));
      expect(nodes['static-server']!.sshKeyName, equals('static-key'));
    });

    test('getServers(only:) keeps the ssh_key of the selected nodes',
        () async {
      final provider = await SelfHosting.load(
        tempDir,
        cloudProviders: {'hetzner': mockCloud},
      );
      final nodes = (await provider.getServers(only: ['other-server'])).toList();

      expect(nodes.single.sshKeyPath, equals('/opt/keys/other-key'));
    });
  });

  group('Key files - ProviderFactory.autoDetect', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('nix-infra-test-');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    DotEnv envOf(Map<String, String> values) => DotEnv()..addAll(values);

    test('a servers.yaml node keeps its ssh_key', () async {
      await File('${tempDir.path}/servers.yaml').writeAsString('''
servers:
  server:
    ip: 192.168.1.10
    ssh_key: ./ssh/key
''');
      final provider = await ProviderFactory.autoDetect(
        workingDir: tempDir,
        env: envOf({}),
        sshKeyName: 'key',
      );
      final node = (await provider.getServers()).single;

      expect(node.sshKeyPath, equals('./ssh/key'));
      expect(node.getEffectiveSshKeyPath(tempDir.path),
          equals('${tempDir.path}/ssh/key'));
    });

    test('a Hetzner project gives a HetznerCloud', () async {
      final provider = await ProviderFactory.autoDetect(
        workingDir: tempDir,
        env: envOf({'HCLOUD_TOKEN': 'test-token'}),
        sshKeyName: 'key',
      );

      expect(provider, isA<HetznerCloud>());
    });
  });

  group('Key files - HetznerCloud', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('nix-infra-test-');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    final apiServer = {
      'name': 'web001',
      'id': 42,
      'public_net': {
        'ipv4': {'ip': '203.0.113.7'},
      },
    };

    test('nodeFromApiServer uses ssh/<name>', () {
      final provider = HetznerCloud(token: 'test-token', sshKey: 'my-key');
      final node = provider.nodeFromApiServer(apiServer);

      expect(node.name, equals('web001'));
      expect(node.ipAddr, equals('203.0.113.7'));
      expect(node.id, equals(42));
      expect(node.cloudProvider, equals('hetzner'));
      expect(node.sshKeyName, equals('my-key'));
      expect(node.sshKeyPath, isNull);
      expect(node.getEffectiveSshKeyPath('/project'),
          equals('/project/ssh/my-key'));
    });

    Map<String, Object?> apiServerWith({String name = 'web001', Object? ipv4}) =>
        {
          'name': name,
          'id': 42,
          'public_net': {'ipv4': ipv4},
        };

    void expectRefused(Map<String, Object?> server, Object text) {
      final provider = HetznerCloud(token: 'test-token', sshKey: 'my-key');
      expect(() => provider.nodeFromApiServer(server),
          throwsA(isA<Exception>().having((e) => '$e', 'message', text)));
    }

    test('nodeFromApiServer refuses what is not an IP address', () {
      for (final address in ['1.2.3.4; id', 'web001.example.com', '']) {
        expectRefused(apiServerWith(ipv4: {'ip': address}),
            contains('Server "web001": public IPv4 address "$address"'));
      }
    });

    test('nodeFromApiServer names a server without an IPv4 address', () {
      expectRefused(apiServerWith(ipv4: null),
          contains('Server "web001": it has no public IPv4 address'));
    });

    test('nodeFromApiServer refuses a name that is not a file name', () {
      expectRefused(
          apiServerWith(name: '../x', ipv4: {'ip': '203.0.113.7'}),
          contains('Server "../x": name'));
    });

    test('publicKeyForRegistration reads ssh/<name>.pub', () async {
      await Directory('${tempDir.path}/ssh').create();
      await File('${tempDir.path}/ssh/my-key.pub')
          .writeAsString('ssh-ed25519 AAAAproject comment\n');
      final provider = HetznerCloud(token: 'test-token', sshKey: 'my-key');

      expect(await provider.publicKeyForRegistration(tempDir, 'my-key'),
          equals('ssh-ed25519 AAAAproject comment'));
    });

    test('publicKeyForRegistration without a key file fails as before',
        () async {
      final provider = HetznerCloud(token: 'test-token', sshKey: 'my-key');

      expect(() => provider.publicKeyForRegistration(tempDir, 'my-key'),
          throwsA(isA<FileSystemException>()));
    });
  });

  group('HetznerCloud compares the public key of a registered key', () {
    late Directory tempDir;
    late String ownKey;

    /// The requests that change something at Hetzner.
    late List<http.Request> changes;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('nix-infra-test-');
      ownKey = publicKey();
      changes = [];
      await File('${tempDir.path}/ssh/my-key.pub').create(recursive: true);
      await File('${tempDir.path}/ssh/my-key.pub')
          .writeAsString('$ownKey me@project\n');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    /// A provider for a Hetzner project whose key `my-key` is [registered],
    /// or that has no such key.
    HetznerCloud provider(String? registered) => HetznerCloud(
        token: 'test-token',
        sshKey: 'my-key',
        client: MockClient((request) async {
          if (request.method == 'GET') {
            return http.Response(
                jsonEncode({
                  'ssh_keys': [
                    if (registered != null)
                      {'id': 12, 'name': 'my-key', 'public_key': registered},
                  ],
                }),
                200);
          }
          changes.add(request);
          return http.Response('', request.method == 'POST' ? 201 : 204);
        }));

    /// An error that names the key, both fingerprints and [advice].
    Matcher isOtherKey(String registered, String advice) =>
        throwsA(isA<Exception>().having(
            (e) => '$e',
            'message',
            allOf(
              contains('"my-key" at Hetzner Cloud is not the key of this '
                  'project'),
              contains('At Hetzner Cloud: $registered'),
              contains('In this project:  ${fingerprint(ownKey)}'),
              contains(advice),
            )));

    test('add: the same key with another comment is used', () async {
      await provider('$ownKey someone@else')
          .addSshKeyToCloudProvider(tempDir, 'my-key');
      expect(changes, isEmpty);
    });

    test('add: another key stops, with both fingerprints', () async {
      final other = publicKey();
      await expectLater(
          provider('$other me@project')
              .addSshKeyToCloudProvider(tempDir, 'my-key'),
          isOtherKey(fingerprint(other), 'does not use it'));
      expect(changes, isEmpty);
    });

    test('add: a registered key that cannot be read is another key', () async {
      await expectLater(
          provider('nonsense').addSshKeyToCloudProvider(tempDir, 'my-key'),
          isOtherKey('not readable', 'does not use it'));
    });

    test('add: no key of that name: the own key is registered', () async {
      await provider(null).addSshKeyToCloudProvider(tempDir, 'my-key');
      expect(changes.single.method, 'POST');
      expect(jsonDecode(changes.single.body),
          {'name': 'my-key', 'public_key': '$ownKey me@project'});
    });

    test('add: a public key file that is not a public key', () async {
      await File('${tempDir.path}/ssh/my-key.pub').writeAsString('nonsense');
      await expectLater(
          provider(ownKey).addSshKeyToCloudProvider(tempDir, 'my-key'),
          throwsA(isA<Exception>().having((e) => '$e', 'message',
              contains('"my-key" of this project is not an OpenSSH'))));
    });

    test('createNodes: another key stops before a server is created', () async {
      final other = publicKey();
      await expectLater(
          createNodes(tempDir, ['web001'],
              provider: provider(other),
              sshKeyName: 'my-key',
              location: 'hel1',
              machineType: 'cx22',
              placementGroup: 'group'),
          isOtherKey(fingerprint(other), 'does not use it'));
      expect(changes, isEmpty);
    });

    test('remove: the same key with another comment is removed', () async {
      await provider('$ownKey someone@else')
          .removeSshKeyFromCloudProvider(tempDir, 'my-key');
      expect(changes.single.method, 'DELETE');
      expect(changes.single.url.path, '/v1/ssh_keys/12');
    });

    test('remove: another key is not removed', () async {
      final other = publicKey();
      await expectLater(
          provider(other).removeSshKeyFromCloudProvider(tempDir, 'my-key'),
          isOtherKey(fingerprint(other), 'It was not removed'));
      expect(changes, isEmpty);
    });

    test('remove: no key of that name', () async {
      await provider(null).removeSshKeyFromCloudProvider(tempDir, 'my-key');
      expect(changes, isEmpty);
    });

    test('fingerprintOfKeyToRemove', () async {
      final other = publicKey();
      expect(
          await provider('$ownKey someone@else')
              .fingerprintOfKeyToRemove(tempDir, 'my-key'),
          fingerprint(ownKey));
      expect(await provider(null).fingerprintOfKeyToRemove(tempDir, 'my-key'),
          isNull);
      await expectLater(
          provider(other).fingerprintOfKeyToRemove(tempDir, 'my-key'),
          isOtherKey(fingerprint(other), 'It was not removed'));
      expect(changes, isEmpty);
    });
  });
}

/// The line of a new Ed25519 public key, without a comment.
String publicKey() =>
    'ssh-ed25519 ${base64.encode(fakeKeyBlob('ssh-ed25519'))}';

String fingerprint(String publicKey) =>
    sshKeyFingerprint(base64.decode(publicKey.split(' ')[1]));