import 'dart:convert';
import 'dart:io';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:http/http.dart' as http;
import 'package:http/http.dart';

import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/ssh_key_errors.dart';
import 'package:nix_infra/ssh_key_map.dart';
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

  /// The public key that [addSshKeyToCloudProvider] registers as [keyName]:
  ///
  /// - With a key map ([_sshKeyMapPath], `SSH_KEY_MAP_PATH`): the public key
  ///   of its `default` entry, which the agent lists for that fingerprint
  ///   (design §6.3). A key map without `default`, or whose `default` is
  ///   not available, throws a readable Exception.
  /// - Otherwise `<workingDir>/ssh/<keyName>.pub`. A missing file throws a
  ///   [FileSystemException], as before.
  Future<String> publicKeyForRegistration(
      Directory workingDir, String keyName) async {
    final keyMapPath = _sshKeyMapPath;
    if (keyMapPath != null) {
      return _publicKeyOfDefaultEntry(workingDir, keyMapPath, keyName);
    }
    return await File('${workingDir.path}/ssh/$keyName.pub').readAsString();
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

  @override
  Future<void> addSshKeyToCloudProvider(
      Directory workingDir, String keyName) async {
    final sshKey = await _findSshKey(keyName);

    if (sshKey == null) {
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

    // if ! hcloud ssh-key describe $SSH_KEY_NAME 1>/dev/null; then
    //   if [ ! -f ${workingdir.path}/ssh/$SSH_KEY_NAME.pub ]; then
    //     echo "The ssh-key could not be found on this machine, these are available:"
    //     ls $HOME/.ssh/*.pub
    //     exit -1
    //   fi
    //   echo "SSH-key not registered with hetzner cloud, adding..."
    //   hcloud ssh-key create --name $SSH_KEY_NAME --public-key-from-file $HOME/.ssh/$SSH_KEY_NAME.pub
    // fi
  }

  @override
  Future<void> removeSshKeyFromCloudProvider(
      Directory workingDir, String keyName) async {
    // TODO: Should we check that we have a matching publickey so
    // we don't remove one by mistake?
    final sshKey = await _findSshKey(keyName);

    if (sshKey != null) {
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
