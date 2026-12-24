import 'dart:convert';
import 'dart:io';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:http/http.dart' as http;
import 'package:http/http.dart';

import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/ssh_key_errors.dart';
import 'package:nix_infra/ssh_key_map.dart';
import 'package:nix_infra/ssh_key_path.dart';
import 'package:nix_infra/types.dart';
import 'provider.dart';

const hetznerApiHost = 'api.hetzner.cloud';
// ignore: constant_identifier_names
const BOOTSTRAP_OS = 'ubuntu-22.04';

/// The largest page that the Hetzner API gives (`per_page`; its default is 25).
const _maxPerPage = 50;

class HetznerCloud implements InfrastructureProvider {
  String? _token;
  String? _sshKey;
  String? _sshKeyMapPath;
  String? _sshAgentSocket;
  final http.Client _client;

  /// [sshKey] is the name of the SSH key at Hetzner. It may be empty when
  /// the command only connects and [sshKeyMapPath] is set.
  ///
  /// [sshKeyMapPath]: the key map of `SSH_KEY_MAP_PATH` (absolute). Each
  /// listing reads it again and sets the key source of each server;
  /// [sshAgentSocket] (`SSH_AUTH_SOCK`) goes into an agent key source.
  ///
  /// [client] sends every request to the Hetzner API (default: a new
  /// [http.Client]). The provider never closes it.
  HetznerCloud(
      {required String token,
      required String sshKey,
      String? sshKeyMapPath,
      String? sshAgentSocket,
      http.Client? client})
      : _client = client ?? http.Client() {
    _token = token;
    _sshKey = sshKey;
    _sshKeyMapPath = sshKeyMapPath;
    _sshAgentSocket = sshAgentSocket;
  }

  Map<String, String> _getHeaders() {
    final authHeaders = {
      'Authorization': 'Bearer $_token',
      'Content-Type': 'application/json',
    };
    return authHeaders;
  }

  /// Every entry of the list endpoint [path] of the Hetzner API, read page by
  /// page. [key] is the field of the response that holds the entries (such as
  /// `servers`); [query] is sent with each request.
  ///
  /// `meta.pagination.next_page` of a response names the next page; it is null
  /// on the last one. An HTTP status above 399 throws an Exception with the
  /// message of the API. A next page that is not after the current one also
  /// throws, so that a broken response neither loops forever nor gives an
  /// incomplete list.
  Future<List<dynamic>> _getAllPages(String path, String key,
      {Map<String, String> query = const {}}) async {
    final entries = <dynamic>[];
    int? page = 1;
    while (page != null) {
      final url = Uri.https(hetznerApiHost, path,
          {...query, 'page': '$page', 'per_page': '$_maxPerPage'});
      final response = await _client.get(url, headers: _getHeaders());
      if (response.statusCode > 399) {
        throw Exception(_apiErrorMessage(response));
      }

      final body = jsonDecode(response.body);
      entries.addAll(body[key]);

      final int? nextPage = body['meta']?['pagination']?['next_page'];
      if (nextPage != null && nextPage <= page) {
        throw Exception('Unexpected response of the Hetzner Cloud API: page '
            '$page of $path names page $nextPage as the next page.');
      }
      page = nextPage;
    }
    return entries;
  }

  /// The error message of the API in [response], or its status code and body
  /// when the body is not an error object of the API.
  String _apiErrorMessage(Response response) {
    try {
      return jsonDecode(response.body)['error']['message'] as String;
    } catch (_) {
      return 'Hetzner Cloud API: HTTP ${response.statusCode}: '
          '${response.body}';
    }
  }

  @override
  String get providerName => 'Hetzner Cloud';

  @override
  bool get supportsCreateServer => true;

  @override
  bool get supportsAddSshKey => true;

  @override
  bool get supportsDestroyServer => true;

  @override
  bool get supportsPlacementGroups => true;

  Future<Iterable<PlacementGroup>> getPlacementGroups() async {
    final groups =
        await _getAllPages('/v1/placement_groups', 'placement_groups');
    return [
      for (final group in groups)
        PlacementGroup(DateTime.parse(group['created']), group['id'],
            group['name'], group['type']),
    ];
  }

  Future<PlacementGroup> createPlacementGroup(String name) async {
    final url = Uri.https(hetznerApiHost, '/v1/placement_groups');
    final response = await _client.post(url,
        headers: _getHeaders(),
        body: jsonEncode({
          'name': name,
          'type': 'spread',
        }));
    if (response.statusCode > 399) {
      final body = JsonDecoder().convert(response.body);
      throw Exception(body['error']['message']);
    }

    final body = JsonDecoder().convert(response.body);
    final placementGroup = body['placement_group'];
    return PlacementGroup(DateTime.parse(placementGroup['created']),
        placementGroup['id'], placementGroup['name'], placementGroup['type']);
  }

  Future<void> destroyPlacementGroup(int id) async {
    final url = Uri.https(hetznerApiHost, '/v1/placement_groups', {'id': id});
    final response = await _client.delete(url);
    if (response.statusCode > 399) {
      final body = JsonDecoder().convert(response.body);
      throw Exception(body['error']['message']);
    }
  }

  @override
  Future<Iterable<ClusterNode>> getServers({List<String>? only}) async {
    var servers = await _getAllPages('/v1/servers', 'servers');

    if (only != null) {
      // Check if any requested servers don't exist
      final availableNames = servers.map((s) => s['name'] as String).toSet();
      final requestedNames = only.toSet();
      final missingServers = requestedNames.difference(availableNames);

      if (missingServers.isNotEmpty) {
        throw Exception(
            'Server(s) not found in Hetzner Cloud: ${missingServers.join(", ")}\n'
            'Available servers: ${availableNames.join(", ")}');
      }

      servers = servers.where((node) => only.contains(node['name'])).toList();
    }

    return nodesFromApiServers(servers);
  }

  /// The [ClusterNode]s of the server objects [servers] of the Hetzner API
  /// (`GET /v1/servers`), built now (not lazily).
  ///
  /// With a key map ([_sshKeyMapPath]) the key map is read once for this
  /// listing, at each call, and each node gets its key source
  /// (`keySourcesForListing` of lib/ssh_key_map.dart).
  List<ClusterNode> nodesFromApiServers(Iterable<dynamic> servers) {
    final keySourceOf =
        keySourcesForListing(_sshKeyMapPath, agentSocket: _sshAgentSocket);
    return [
      for (final server in servers)
        nodeFromApiServer(server,
            keySource: keySourceOf(server['name'] as String)),
    ];
  }

  /// The [ClusterNode] of one server object of the Hetzner API
  /// (`GET /v1/servers`). [keySource] is the key source of the node
  /// (default: a key file); [nodesFromApiServers] takes it from the key map.
  ///
  /// Throws an [Exception] that names the server when its name cannot be a
  /// file name, or when it has no public IPv4 address.
  ClusterNode nodeFromApiServer(dynamic server,
      {NodeKeySource keySource = const KeyFileSource()}) {
    final String name = server['name'];
    final address = server['public_net']?['ipv4']?['ip'];
    if (address is! String) {
      throw serverEntryException(name,
          'it has no public IPv4 address at Hetzner. nix-infra needs one.');
    }
    return ClusterNode(
        checkServerField(name, 'name', name, checkPathSegment),
        checkServerField(name, 'public IPv4 address', address, checkIpAddress),
        server['id'],
        _sshKey!,
        keySource: keySource,
        cloudProvider: 'hetzner');
  }

  @override
  Future<void> createServer(String name, String machineType, String location,
      String sshKeyName, int? placementGroupId) async {
    final url = Uri.https(hetznerApiHost, '/v1/servers');
    final response = await _client.post(
      url,
      headers: _getHeaders(),
      body: jsonEncode({
        'name': name,
        'server_type': machineType,
        'image': BOOTSTRAP_OS,
        'location': location,
        'ssh_keys': [sshKeyName],
        'public_net': {
          'enable_ipv4': true,
        },
        'placement-group': placementGroupId,
//         'user_data': """#cloud-config
// runcmd:
// - curl https://raw.githubusercontent.com/elitak/nixos-infect/master/nixos-infect | PROVIDER=hetznercloud NIX_CHANNEL=nixos-23.05 bash 2>&1 | tee /tmp/infect.log
// """
      }),
    );

    dynamic body;
    try {
      body = JsonDecoder().convert(response.body);
    } catch (e) {
      // Do nothing
    }

    if (response.statusCode > 399) {
      throw Exception(body['error']['message']);
    }
  }

  @override
  Future<void> destroyServer(int id) async {
    final url = Uri.https(hetznerApiHost, '/v1/servers/$id');
    final response = await _client.delete(
      url,
      headers: _getHeaders(),
    );

    dynamic body;
    try {
      body = JsonDecoder().convert(response.body);
    } catch (e) {
      // Do nothing
    }

    if (response.statusCode > 399) {
      throw Exception(body['error']['message']);
    }
  }

  @override
  Future<String?> getIpAddr(String name) async {
    final servers = await getServers(only: [name]);
    if (servers.isEmpty) return null;
    return servers.first.ipAddr;
  }

  /// The public key that [addSshKeyToCloudProvider] registers as [keyName],
  /// and that a key of that name at Hetzner must be:
  ///
  /// - With a key map ([_sshKeyMapPath], `SSH_KEY_MAP_PATH`): the public key
  ///   of its `default` entry, which the agent lists for that fingerprint
  ///   (design §6.3). A key map without `default`, or whose `default` is
  ///   not available, throws a readable Exception.
  /// - Otherwise the one of `<workingDir>/ssh/<keyName>`: its `.pub` file, or
  ///   else derived from the private key (`publicKeyOfKeyFile` of
  ///   lib/ssh_key_path.dart). Without both files it throws a
  ///   [FileSystemException].
  Future<String> publicKeyForRegistration(
      Directory workingDir, String keyName) async {
    final keyMapPath = _sshKeyMapPath;
    if (keyMapPath != null) {
      return _publicKeyOfDefaultEntry(workingDir, keyMapPath, keyName);
    }
    return publicKeyOfKeyFile('${workingDir.path}/ssh/$keyName');
  }

  /// The public key of the `default` entry of the key map at [keyMapPath].
  /// Only the CLI registers keys, so the texts may name the path.
  Future<String> _publicKeyOfDefaultEntry(
      Directory workingDir, String keyMapPath, String keyName) async {
    final SshKeyMap map;
    try {
      map = loadSshKeyMap(keyMapPath);
    } on SshKeyMapException catch (e) {
      throw Exception('${e.message} ($kSshKeyMapPathEnv: $keyMapPath)');
    }
    final defaultEntry = map.defaultEntry;
    if (defaultEntry == null) {
      throw Exception('The key map has no "default" entry. With a key map, '
          'the public key of its "default" entry is registered at the cloud '
          'provider as "$keyName"; add a "default" entry '
          '($kSshKeyMapPathEnv: $keyMapPath).');
    }
    // A machine that only the default entry names.
    final node = ClusterNode('default', '', 0, keyName,
        keySource: keySourceFor(SshKeyMap(defaultEntry: defaultEntry), '',
            agentSocket: _sshAgentSocket));
    try {
      return await publicKeyOf(workingDir, node);
    } on NodeKeyException catch (e) {
      throw Exception('The public key of the "default" entry of the key map '
          'cannot be registered: ${e.message}');
    }
  }

  /// The SSH key object named [keyName] of the Hetzner API
  /// (`GET /v1/ssh_keys`), or null when there is none.
  Future<dynamic> _findSshKey(String keyName) async {
    final sshKeys = await _getAllPages('/v1/ssh_keys', 'ssh_keys',
        query: {'name': keyName});
    return sshKeys.firstWhere(
      (keyObj) => keyObj['name'] == keyName,
      orElse: () => null,
    );
  }

  /// Throws an [Exception] with both fingerprints and [advice] when [sshKey],
  /// the key object of the Hetzner API with the name [keyName], is another key
  /// than the one of this project ([publicKeyForRegistration]). The comment of
  /// a key does not count.
  Future<void> _checkSameKey(Directory workingDir, String keyName,
      dynamic sshKey, {required String advice}) async {
    final own = parsePublicKeyLine(
        await publicKeyForRegistration(workingDir, keyName));
    if (own == null) {
      throw Exception('The public key "$keyName" of this project is not an '
          'OpenSSH public key. It cannot be compared with the key of that '
          'name at Hetzner Cloud.');
    }
    final publicKey = sshKey['public_key'];
    final registered =
        publicKey is String ? parsePublicKeyLine(publicKey) : null;
    if (registered == own) return;
    throw Exception('The SSH key "$keyName" at Hetzner Cloud is not the key '
        'of this project.\n'
        'At Hetzner Cloud: ${registered?.fingerprint ?? 'not readable'}\n'
        'In this project:  ${own.fingerprint}\n'
        '$advice');
  }

  /// Registers the public key of this project ([publicKeyForRegistration]) as
  /// [keyName], unless it is registered under that name.
  ///
  /// Throws an [Exception] when [keyName] is another key at Hetzner: a server
  /// that is created with that name would trust it.
  @override
  Future<void> addSshKeyToCloudProvider(
      Directory workingDir, String keyName) async {
    final sshKey = await _findSshKey(keyName);

    if (sshKey != null) {
      await _checkSameKey(workingDir, keyName, sshKey,
          advice: 'nix-infra does not use it. Choose another key name, or '
              'rename the key at Hetzner Cloud.');
      return;
    }

    final pubKeyBody = await publicKeyForRegistration(workingDir, keyName);

    final url = Uri.https(hetznerApiHost, '/v1/ssh_keys');
    final response = await _client.post(url,
        headers: _getHeaders(),
        body: jsonEncode({
          'name': keyName,
          'public_key': pubKeyBody,
        }));

    if (response.statusCode == 201) {
      echo('SSH key added successfully.');
    } else {
      final errBody = JsonDecoder().convert(response.body);
      if (errBody['error']['code'] == 'uniqueness_error') {
        echo(errBody['error']['message']);
      } else {
        echo('Failed to add SSH key: ${response.body}');
      }
    }
  }

  /// The advice of [_checkSameKey] when a key is to be removed.
  static const _notRemoved = 'It was not removed. To remove it anyway, use '
      'the Hetzner Cloud Console.';

  /// The SHA-256 fingerprint of the key [keyName] at Hetzner, which
  /// [removeSshKeyFromCloudProvider] would remove, or null when there is no
  /// key of that name.
  ///
  /// Throws an [Exception] when it is another key than the one of this
  /// project: that key is never removed.
  Future<String?> fingerprintOfKeyToRemove(
      Directory workingDir, String keyName) async {
    final sshKey = await _findSshKey(keyName);
    if (sshKey == null) return null;
    await _checkSameKey(workingDir, keyName, sshKey, advice: _notRemoved);
    return parsePublicKeyLine(sshKey['public_key'])!.fingerprint;
  }

  /// Removes the key [keyName] at Hetzner.
  ///
  /// Throws an [Exception], and removes nothing, when it is another key than
  /// the one of this project ([publicKeyForRegistration]).
  @override
  Future<void> removeSshKeyFromCloudProvider(
      Directory workingDir, String keyName) async {
    final sshKey = await _findSshKey(keyName);

    if (sshKey != null) {
      await _checkSameKey(workingDir, keyName, sshKey, advice: _notRemoved);
      final url = Uri.https(hetznerApiHost, '/v1/ssh_keys/${sshKey['id']}');
      final response = await _client.delete(
        url,
        headers: _getHeaders(),
      );

      if (response.statusCode == 204) {
        echo('SSH key removed successfully.');
      } else {
        echo('Failed to remove SSH key: ${response.statusCode.toString()}');
      }
    } else {
      echo('No SSH key named $keyName was found');
    }
  }

  Future<dynamic> getServerAction(ClusterNode node, String command) async {
    final actions =
        await _getAllPages('/v1/servers/${node.id}/actions', 'actions');
    return actions.firstWhere((action) => action['command'] == command);
  }

  Future<int> getCpu(ClusterNode node, {bool debug = false}) async {
    // TODO: Fix this, we are getting an error: "Bad State"
    final now = DateTime.now();
    final params = {
      'type': 'cpu',
      'start': now.subtract(Duration(seconds: 1)).toIso8601String(),
      'end': now.toIso8601String(),
      'step': '1',
    };
    final url =
        Uri.https(hetznerApiHost, '/v1/servers/${node.id}/metrics', params);
    if (debug) echoDebug(url.toString());

    Response? response;
    dynamic body;
    try {
      response = await _client.get(
        url,
        headers: _getHeaders(),
      );
      body = JsonDecoder().convert(response.body);
    } catch (e) {
      // Do nothing
    }

    if (response == null) {
      throw Exception('Could not get CPU metrics');
    }

    if (response.statusCode > 399) {
      throw Exception(body['error']['message']);
    }

    final [_, cpu] = body?['metrics']?['time_series']?['name_of_timeseries']
                ?['values']
            ?.first ??
        [];
    if (cpu == null) {
      return 0;
    } else {
      return int.parse(cpu);
    }
  }
}
