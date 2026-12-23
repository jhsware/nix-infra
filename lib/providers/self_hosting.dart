import 'dart:io';
import 'package:yaml/yaml.dart';

import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/ssh_key_map.dart';
import 'package:nix_infra/types.dart';
import 'provider.dart';

/// The text of [field] in [fields], the entry of the server [name] in
/// servers.yaml, or null when the field is not there.
String? _textField(String name, Map<dynamic, dynamic> fields, String field) {
  final value = fields[field];
  if (value is String?) return value;
  throw serverEntryException(name,
      '$field must be text${value is Map || value is List ? '' : '. Put it in quotes'}');
}

/// Configuration for a self-hosted server loaded from servers.yaml
class SelfHostedServerConfig {
  final String name;
  final String? ipAddr;
  final String sshKeyPath;
  final String? description;
  final String? username;
  final String? provider;
  final String? vpn;
  final Map<String, dynamic>? metadata;

  SelfHostedServerConfig({
    required this.name,
    this.ipAddr,
    required this.sshKeyPath,
    this.description,
    this.username,
    this.provider,
    this.vpn,
    this.metadata,
  });

  /// Whether this server's IP is resolved from a cloud provider at runtime.
  bool get isCloudManaged => provider != null;

  /// Create from a YAML map entry
  ///
  /// Throws an [Exception] that names the server and the field when a value
  /// cannot be used: `ip` must be an IP address or a host name, the name
  /// must be usable as a file name, and `username` and `ssh_key` cannot
  /// contain control characters.
  factory SelfHostedServerConfig.fromYaml(String name, Map<dynamic, dynamic> yaml) {
    checkServerField(name, 'name', name, checkPathSegment, showValue: false);

    String? checked(
        String field, String Function(String value, String what) check,
        {bool showValue = true}) {
      final value = _textField(name, yaml, field);
      return value == null
          ? null
          : checkServerField(name, field, value, check, showValue: showValue);
    }

    final metadata = yaml['metadata'];
    if (metadata != null &&
        (metadata is! Map || metadata.keys.any((key) => key is! String))) {
      throw serverEntryException(
          name, 'metadata must be a map with text as keys');
    }

    return SelfHostedServerConfig(
      name: name,
      ipAddr: checked('ip', checkHost),
      // An error about a key names no path.
      sshKeyPath: checked('ssh_key', checkNoControlChars, showValue: false) ??
          (throw Exception('Server "$name" is missing required field "ssh_key"')),
      description: _textField(name, yaml, 'description'),
      username: checked('username', checkNoControlChars),
      provider: _textField(name, yaml, 'provider'),
      vpn: _vpnFromYaml(yaml['vpn']),
      metadata: metadata == null
          ? null
          : Map<String, dynamic>.from(metadata as Map),
    );
  }

  /// Parse the optional `vpn` field.
  ///
  /// Accepts a string naming the VPN connection/profile required to reach
  /// the server (e.g. `vpn: office-wg`), or `true` for an unnamed VPN
  /// requirement. Absent or `false` means no VPN is needed.
  static String? _vpnFromYaml(dynamic value) {
    if (value == null || value == false) return null;
    if (value == true) return 'default';
    return value.toString();
  }
}

/// Provider for self-hosted servers defined in a servers.yaml file.
/// 
/// This provider manages servers that are defined in a YAML configuration file.
/// Servers can either have a static IP address (self-hosted) or specify a cloud
/// provider (e.g., "hetzner") to resolve their IP at runtime.
/// 
/// Example servers.yaml:
/// ```yaml
/// servers:
///   web-server-1:
///     ip: 192.168.1.10
///     ssh_key: ./ssh/web-server-1
///     description: Primary web server
///     username: root  # optional, defaults to root
///     metadata:       # optional additional data
///       location: rack-1
///       
///   cloud-server-1:
///     provider: hetzner
///     ssh_key: ./ssh/cloud-key
///     description: Cloud managed server
///
///   db-server-1:
///     ip: 192.168.1.20
///     ssh_key: ./ssh/db-server-1
///     description: Primary database server
///     vpn: office-wg  # optional, name of VPN connection required to reach it
/// ```
class SelfHosting implements InfrastructureProvider {
  final Directory _workingDir;
  final Map<String, SelfHostedServerConfig> _servers;
  final Map<String, InfrastructureProvider> _cloudProviders;
  final String? _sshKeyMapPath;
  final String? _sshAgentSocket;

  SelfHosting._internal(this._workingDir, this._servers, this._cloudProviders,
      this._sshKeyMapPath, this._sshAgentSocket);

  /// Load a SelfHosting provider from a servers.yaml file.
  /// 
  /// The [workingDir] is the directory containing the servers.yaml file.
  /// Relative paths in the configuration (like ssh_key paths) will be
  /// resolved relative to this directory.
  /// 
  /// The optional [cloudProviders] map provides cloud provider instances
  /// keyed by provider name (e.g., "hetzner"). These are used to resolve
  /// IPs for servers that specify a `provider` field instead of a static `ip`.
  ///
  /// The optional [sshKeyMapPath] is the key map of `SSH_KEY_MAP_PATH`
  /// (absolute). [getServers] reads it at each call and sets the key source
  /// of each server; [sshAgentSocket] (`SSH_AUTH_SOCK`) goes into an agent
  /// key source. Without [sshKeyMapPath] every server uses a key file.
  static Future<SelfHosting> load(
    Directory workingDir, {
    Map<String, InfrastructureProvider>? cloudProviders,
    String? sshKeyMapPath,
    String? sshAgentSocket,
  }) async {
    final configFile = File('${workingDir.path}/servers.yaml');
    
    if (!await configFile.exists()) {
      throw Exception('servers.yaml not found in ${workingDir.path}');
    }

    final entries = await _readEntries(configFile);
    if (entries == null) {
      throw Exception('servers.yaml must contain a "servers" key');
    }

    final servers = <String, SelfHostedServerConfig>{};
    final providers = cloudProviders ?? {};

    for (final MapEntry(key: name, value: fields) in entries.entries) {
      final config = SelfHostedServerConfig.fromYaml(name, fields);
      final provider = config.provider;

      if (config.ipAddr == null && provider == null) {
        throw Exception('Server "$name" must have either "ip" or "provider" (found neither)');
      }
      if (config.ipAddr != null && provider != null) {
        throw Exception('Server "$name" cannot have both "ip" and "provider"');
      }

      // Validate that cloud provider is available if specified
      if (provider != null && !providers.containsKey(provider)) {
        throw Exception(
          'Server "$name" references cloud provider ${quoteForMessage(provider)} '
          'but it is not configured. Ensure the required credentials are set '
          '(e.g., HCLOUD_TOKEN for hetzner).',
        );
      }

      servers[name] = config;
    }

    return SelfHosting._internal(
        workingDir, servers, providers, sshKeyMapPath, sshAgentSocket);
  }

  /// Check if a servers.yaml file exists in the given directory.
  static Future<bool> hasServersConfig(Directory workingDir) async {
    final configFile = File('${workingDir.path}/servers.yaml');
    return await configFile.exists();
  }

  /// Get the set of cloud provider names referenced in servers.yaml.
  /// 
  /// Returns an empty set if no servers use cloud providers, or if
  /// servers.yaml doesn't exist.
  static Future<Set<String>> getReferencedCloudProviders(Directory workingDir) async {
    final configFile = File('${workingDir.path}/servers.yaml');
    if (!await configFile.exists()) return {};

    final entries = await _readEntries(configFile) ?? {};
    return {
      for (final MapEntry(key: name, value: fields) in entries.entries)
        ?_textField(name, fields, 'provider'),
    };
  }

  /// The fields of each server in [configFile], by server name, or null
  /// when the file has no `servers` key.
  static Future<Map<String, YamlMap>?> _readEntries(File configFile) async {
    final yaml = loadYaml(await configFile.readAsString());
    final servers = yaml is YamlMap ? yaml['servers'] : null;
    if (servers == null) return null;
    if (servers is! YamlMap) {
      throw Exception('"servers" in servers.yaml must hold a name and fields '
          'for each server');
    }

    final entries = <String, YamlMap>{};
    for (final MapEntry(key: name, value: fields) in servers.entries) {
      if (name is! String) {
        throw Exception('The server name ${quoteForMessage('$name')} in '
            'servers.yaml must be text. Put it in quotes.');
      }
      if (fields is! YamlMap) {
        throw serverEntryException(name, 'it must have fields such as "ip" '
            'and "ssh_key" in servers.yaml');
      }
      entries[name] = fields;
    }
    return entries;
  }

  @override
  String get providerName => 'Self-Hosting';

  @override
  bool get supportsCreateServer => false;
  
  @override
  bool get supportsAddSshKey => false;

  @override
  bool get supportsDestroyServer => false;

  @override
  bool get supportsPlacementGroups => false;

  /// Extract the SSH key name from a path.
  /// 
  /// For example: ./ssh/my-key -> my-key
  String _extractSshKeyName(String sshKeyPath) {
    final parts = sshKeyPath.split('/');
    return parts.last;
  }

  @override
  Future<Iterable<ClusterNode>> getServers({List<String>? only}) async {
    var serverConfigs = _servers.values;
    
    if (only != null) {
      // Check if any requested servers don't exist
      final availableNames = _servers.keys.toSet();
      final requestedNames = only.toSet();
      final missingServers = requestedNames.difference(availableNames);
      
      if (missingServers.isNotEmpty) {
        throw Exception(
          'Server(s) not found in servers.yaml: ${missingServers.join(", ")}\n'
          'Available servers: ${availableNames.join(", ")}'
        );
      }
      
      serverConfigs = serverConfigs.where((s) => only.contains(s.name));
    }

    // The key map is read again at each listing (design §4.1); without
    // SSH_KEY_MAP_PATH every server keeps its key file.
    final keySourceOf =
        keySourcesForListing(_sshKeyMapPath, agentSocket: _sshAgentSocket);

    final nodes = <ClusterNode>[];
    for (final config in serverConfigs) {
      final sshKeyName = _extractSshKeyName(config.sshKeyPath);
      
      // Resolve IP: static from config or dynamic from cloud provider
      String ipAddr;
      if (config.isCloudManaged) {
        final cloudProvider = _cloudProviders[config.provider];
        if (cloudProvider == null) {
          throw Exception(
            'Cloud provider "${config.provider}" not configured for server "${config.name}"',
          );
        }
        final resolvedIp = await cloudProvider.getIpAddr(config.name);
        if (resolvedIp == null) {
          throw Exception(
            'Server "${config.name}" not found in ${config.provider}',
          );
        }
        ipAddr = resolvedIp;
      } else {
        ipAddr = config.ipAddr!;
      }
      
      final node = ClusterNode(
        config.name,
        ipAddr,
        config.name.hashCode, // Use name hash as ID
        sshKeyName,
        sshKeyPath: config.sshKeyPath,
        keySource: keySourceOf(config.name),
        vpn: config.vpn,
        cloudProvider: config.provider,
      );
      // Set custom username if specified
      if (config.username != null) {
        node.username = config.username!;
      }
      nodes.add(node);
    }
    
    return nodes;
  }

  @override
  Future<void> createServer(
    String name,
    String machineType,
    String location,
    String sshKeyName,
    int? placementGroupId,
  ) async {
    throw UnsupportedError(
      'Self-hosted provider does not support creating servers. '
      'Add servers manually to servers.yaml instead.',
    );
  }

  @override
  Future<void> destroyServer(int id) async {
    throw UnsupportedError(
      'Self-hosted provider does not support destroying servers. '
      'Remove servers manually from servers.yaml instead.',
    );
  }

  @override
  Future<String?> getIpAddr(String name) async {
    final server = _servers[name];
    if (server == null) return null;
    
    if (server.isCloudManaged) {
      final cloudProvider = _cloudProviders[server.provider];
      if (cloudProvider == null) return null;
      return await cloudProvider.getIpAddr(name);
    }
    
    return server.ipAddr;
  }

  @override
  Future<void> addSshKeyToCloudProvider(Directory workingDir, String keyName) async {
    // No-op for self-hosted servers - SSH keys are managed manually
    echo('Self-hosted provider: SSH keys are managed manually, skipping cloud registration.');
  }

  @override
  Future<void> removeSshKeyFromCloudProvider(Directory workingDir, String keyName) async {
    // No-op for self-hosted servers - SSH keys are managed manually
    echo('Self-hosted provider: SSH keys are managed manually, skipping cloud removal.');
  }

  /// Get all server configurations.
  Map<String, SelfHostedServerConfig> get servers => Map.unmodifiable(_servers);

  /// Get a specific server configuration by name.
  SelfHostedServerConfig? getServerConfig(String name) => _servers[name];

  /// Verify SSH connectivity to all configured servers.
  /// 
  /// Returns a map of server names to their connectivity status (true if reachable).
  Future<Map<String, bool>> verifyConnectivity() async {
    final results = <String, bool>{};
    
    for (final server in _servers.values) {
      try {
        final sshKeyPath = _resolveSshKeyPathInternal(server.sshKeyPath);
        final keyFile = File(sshKeyPath);
        
        if (!await keyFile.exists()) {
          echo('WARNING: SSH key not found for ${server.name}: $sshKeyPath');
          results[server.name] = false;
          continue;
        }
        
        // TODO: Add actual SSH connectivity test
        results[server.name] = true;
      } catch (e) {
        results[server.name] = false;
      }
    }
    
    return results;
  }
  
  /// Internal helper to resolve SSH key path.
  String _resolveSshKeyPathInternal(String sshKeyPath) {
    if (sshKeyPath.startsWith('/')) {
      return sshKeyPath;
    }
    return '${_workingDir.path}/$sshKeyPath';
  }
}
