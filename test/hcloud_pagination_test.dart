// HetznerCloud reads every page of the lists of the Hetzner Cloud API. A mock
// HTTP client answers; nothing here contacts the API.
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

import 'support/fake_ssh_agent.dart' show fakeKeyBlob;

/// A server object of `GET /v1/servers`, with the fields that are read.
Map<String, dynamic> server(int id) => {
      'id': id,
      'name': 'node-$id',
      'public_net': {
        'ipv4': {'ip': '203.0.113.$id'}
      },
    };

Map<String, dynamic> placementGroup(int id) => {
      'id': id,
      'name': 'group-$id',
      'type': 'spread',
      'created': '2026-01-0${id}T12:00:00+00:00',
    };

http.Response json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status,
        headers: {'content-type': 'application/json'});

http.Response apiError(int status, String code, String message) => json({
      'error': {'code': code, 'message': message}
    }, status);

/// The answer of a list endpoint to [request]: the page that its `page` query
/// names (default 1) of [pages], under [key].
http.Response listPage(
    http.Request request, String key, List<List<Object>> pages) {
  final page = int.parse(request.url.queryParameters['page'] ?? '1');
  return json({
    key: pages[page - 1],
    'meta': {
      'pagination': {
        'page': page,
        'per_page': 50,
        'previous_page': page > 1 ? page - 1 : null,
        'next_page': page < pages.length ? page + 1 : null,
        'last_page': pages.length,
        'total_entries': pages.expand((p) => p).length,
      }
    },
  });
}

void main() {
  /// The requests that the mock client got, in order.
  late List<http.Request> requests;

  setUp(() => requests = []);

  HetznerCloud provider(http.Response Function(http.Request) answer) =>
      HetznerCloud(
          token: 'test-token',
          sshKey: 'my-key',
          client: MockClient((request) async {
            requests.add(request);
            // Fail instead of looping forever.
            if (requests.length > 10) throw StateError('Too many requests');
            return answer(request);
          }));

  List<String?> requestedPages() =>
      [for (final r in requests) r.url.queryParameters['page']];

  Matcher throwsMessage(Object? message) => throwsA(isA<Exception>()
      .having((e) => e.toString(), 'toString()', message));

  group('getServers', () {
    final pages = [
      [server(1), server(2)],
      [server(3), server(4)],
      [server(5)],
    ];
    http.Response answer(http.Request r) => listPage(r, 'servers', pages);

    test('gives every server of three pages once', () async {
      final nodes = await provider(answer).getServers();

      expect(nodes.map((n) => n.name),
          ['node-1', 'node-2', 'node-3', 'node-4', 'node-5']);
      expect(nodes.last.id, 5);
      expect(nodes.last.ipAddr, '203.0.113.5');
      expect(requestedPages(), ['1', '2', '3']);
      for (final request in requests) {
        expect(request.method, 'GET');
        expect(request.url.host, hetznerApiHost);
        expect(request.url.path, '/v1/servers');
        expect(request.url.queryParameters['per_page'], '50');
        expect(request.headers['Authorization'], 'Bearer test-token');
      }
    });

    test('only: finds a server on the last page', () async {
      final nodes = await provider(answer).getServers(only: ['node-5']);
      expect(nodes.map((n) => n.name), ['node-5']);
    });

    test('only: a name on no page is not found, after every page was read',
        () async {
      await expectLater(
          provider(answer).getServers(only: ['node-1', 'missing']),
          throwsMessage(allOf(
              contains('Server(s) not found in Hetzner Cloud: missing\n'),
              contains('node-1, node-2, node-3, node-4, node-5'))));
      expect(requestedPages(), ['1', '2', '3']);
    });

    test('a project without servers gives an empty list', () async {
      final nodes =
          await provider((r) => listPage(r, 'servers', [[]])).getServers();
      expect(nodes, isEmpty);
      expect(requestedPages(), ['1']);
    });
  });

  test('getPlacementGroups gives the groups of two pages', () async {
    final groups = await provider((r) => listPage(r, 'placement_groups', [
          [placementGroup(1), placementGroup(2)],
          [placementGroup(3)],
        ])).getPlacementGroups();

    expect(groups.map((g) => g.name), ['group-1', 'group-2', 'group-3']);
    expect(groups.map((g) => g.id), [1, 2, 3]);
    expect(requestedPages(), ['1', '2']);
    expect(requests.first.url.path, '/v1/placement_groups');
  });

  test('getServerAction finds an action on the second page', () async {
    final action = await provider((r) => listPage(r, 'actions', [
          [
            {'id': 1, 'command': 'create_server', 'progress': 100}
          ],
          [
            {'id': 2, 'command': 'start_server', 'progress': 40}
          ],
        ])).getServerAction(
        ClusterNode('node-7', '203.0.113.7', 7, 'my-key'), 'start_server');

    expect(action['progress'], 40);
    expect(requests.first.url.path, '/v1/servers/7/actions');
  });

  group('SSH keys', () {
    final publicKey =
        'ssh-ed25519 ${base64.encode(fakeKeyBlob('ssh-ed25519'))}';
    final pages = [
      [
        {'id': 11, 'name': 'other-key', 'public_key': publicKey}
      ],
      [
        {'id': 12, 'name': 'my-key', 'public_key': publicKey}
      ],
    ];
    late Directory workingDir;

    setUp(() {
      workingDir = Directory.systemTemp.createTempSync('nix_infra_hcloud_');
      File('${workingDir.path}/ssh/my-key.pub')
        ..createSync(recursive: true)
        ..writeAsStringSync('$publicKey\n');
    });

    tearDown(() => workingDir.deleteSync(recursive: true));

    test('add: a key on the second page is not registered again', () async {
      await provider((r) => listPage(r, 'ssh_keys', pages))
          .addSshKeyToCloudProvider(workingDir, 'my-key');

      expect(requests.map((r) => r.method), ['GET', 'GET']);
      expect(requestedPages(), ['1', '2']);
      expect(requests.map((r) => r.url.queryParameters['name']),
          ['my-key', 'my-key']);
    });

    test('remove: deletes a key on the second page by its id', () async {
      await provider((r) => r.method == 'DELETE'
              ? http.Response('', 204)
              : listPage(r, 'ssh_keys', pages))
          .removeSshKeyFromCloudProvider(workingDir, 'my-key');

      expect(requests.map((r) => r.method), ['GET', 'GET', 'DELETE']);
      expect(requests.last.url.path, '/v1/ssh_keys/12');
    });

    test('a failed lookup throws; nothing is registered or deleted', () async {
      final hcloud = provider((_) =>
          apiError(401, 'unauthorized', 'unable to authenticate'));

      await expectLater(hcloud.addSshKeyToCloudProvider(workingDir, 'my-key'),
          throwsMessage('Exception: unable to authenticate'));
      await expectLater(
          hcloud.removeSshKeyFromCloudProvider(workingDir, 'my-key'),
          throwsMessage('Exception: unable to authenticate'));
      expect(requests.map((r) => r.method), ['GET', 'GET']);
    });
  });

  group('errors', () {
    test('a 401 throws the message of the API', () async {
      final hcloud = provider((_) =>
          apiError(401, 'unauthorized', 'unable to authenticate'));

      await expectLater(hcloud.getServers(),
          throwsMessage('Exception: unable to authenticate'));
      await expectLater(hcloud.getPlacementGroups(),
          throwsMessage('Exception: unable to authenticate'));
    });

    test('an error on a later page throws, not an incomplete list', () async {
      final hcloud = provider((r) => r.url.queryParameters['page'] == '2'
          ? apiError(429, 'rate_limit_exceeded', 'limit reached')
          : listPage(r, 'servers', [
              [server(1)],
              [server(2)],
            ]));

      await expectLater(
          hcloud.getServers(), throwsMessage('Exception: limit reached'));
    });

    test('an error that is not JSON gives the status code and the body',
        () async {
      final hcloud = provider((_) => http.Response('Bad Gateway', 502));

      await expectLater(hcloud.getServers(),
          throwsMessage(allOf(contains('502'), contains('Bad Gateway'))));
    });

    test('a next page that does not increase throws', () async {
      final hcloud = provider((_) => json({
            'servers': [server(1)],
            'meta': {
              'pagination': {'page': 1, 'next_page': 1}
            },
          }));

      await expectLater(hcloud.getServers(),
          throwsMessage(contains('Unexpected response')));
      expect(requests, hasLength(1));
    });
  });
}
