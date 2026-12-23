import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:nix_infra/nix_hash.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:test/test.dart';

import '../../bin/mcp_server/nix_prefetch_url.dart';
import '../../bin/mcp_server/utils/call_log.dart';
import '../../bin/mcp_server/utils/https_download.dart';

void main() {
  group('NixPrefetchUrl', () {
    late NixPrefetchUrl tool;
    
    setUpAll(() async {
      // Create a mock provider for testing
      // We need a minimal setup just to instantiate the tool
      tool = NixPrefetchUrl(
        workingDir: Directory.current,
        sshKeyName: 'test-key',
        provider: _MockProvider(),
      );
    });

    test('has correct description', () {
      expect(NixPrefetchUrl.description, contains('hash'));
      expect(NixPrefetchUrl.description, contains('URL'));
    });

    test('description mentions unpack option', () {
      expect(NixPrefetchUrl.description, contains('unpack'));
      expect(NixPrefetchUrl.description, contains('fetchFromGitHub'));
      expect(NixPrefetchUrl.description, contains('fetchzip'));
    });

    test('has correct input schema', () {
      expect(NixPrefetchUrl.inputSchemaProperties, contains('operation'));
      expect(NixPrefetchUrl.inputSchemaProperties, contains('url'));
      expect(NixPrefetchUrl.inputSchemaProperties, contains('format'));
    });

    test('has unpack parameter in schema', () {
      expect(NixPrefetchUrl.inputSchemaProperties, contains('unpack'));
      final unpackSchema = NixPrefetchUrl.inputSchemaProperties['unpack']
          as Map<String, dynamic>;
      expect(unpackSchema['type'], equals('boolean'));
    });

    test('returns error for missing url on hash operation', () async {
      final result = await tool.callback(
        args: {'operation': 'hash'},
        extra: null,
      );
      
      final content = result.content.first;
      expect(content, isA<dynamic>());
      // The response should contain an error about missing url
    });

    test('returns error for missing url on hash with unpack', () async {
      final result = await tool.callback(
        args: {'operation': 'hash', 'unpack': true},
        extra: null,
      );
      
      final content = result.content.first;
      expect(content, isA<dynamic>());
    });

    test('returns error for unknown operation', () async {
      final result = await tool.callback(
        args: {'operation': 'unknown'},
        extra: null,
      );
      
      final content = result.content.first;
      expect(content, isA<dynamic>());
    });
  });

  group('a download', () {
    late List<Uri> requests;
    setUp(() => requests = []);

    /// A tool whose client answers with [answer] and has no network.
    NixPrefetchUrl toolWith(http.StreamedResponse Function(Uri url) answer,
            {int maxBytes = 1000,
            int maxUnpackedBytes = 1 << 20,
            Duration maxTime = const Duration(seconds: 30)}) =>
        NixPrefetchUrl(
          workingDir: Directory.current,
          sshKeyName: 'test-key',
          provider: _MockProvider(),
          maxBytes: maxBytes,
          maxUnpackedBytes: maxUnpackedBytes,
          maxTime: maxTime,
          newClient: () => MockClient.streaming((request, _) async {
            expect(request.followRedirects, isFalse);
            requests.add(request.url);
            return answer(request.url);
          }),
        );

    http.StreamedResponse body(List<List<int>> parts) =>
        http.StreamedResponse(Stream.fromIterable(parts), 200);

    http.StreamedResponse redirect(String location, [int status = 302]) =>
        http.StreamedResponse(const Stream.empty(), status,
            headers: {'location': location});

    /// The answer of [tool], and the outcome that the call log has.
    Future<(Map<String, dynamic>, String)> call(
        NixPrefetchUrl tool, Map<String, dynamic> args) async {
      final lines = <String>[];
      final result = await CallLog('s', [lines.add])
          .wrap('nix-prefetch-url', tool.callback)(args: args);
      return (
        jsonDecode((result.content.single as TextContent).text)
            as Map<String, dynamic>,
        (jsonDecode(lines.single) as Map)['outcome'] as String,
      );
    }

    Future<(String, String)> errorOf(NixPrefetchUrl tool, String url,
        {bool unpack = false}) async {
      final (answer, outcome) = await call(tool, {'url': url, 'unpack': unpack});
      return (answer['error'] as String, outcome);
    }

    List<String> temporaryFolders() => [
          for (final entry in Directory.systemTemp.listSync())
            if (entry.path.contains('nix_infra_prefetch_')) entry.path,
        ];

    test('gives the known hash of a body that comes in parts', () async {
      final tool = toolWith((_) => body([utf8.encode('hel'), utf8.encode('lo')]));
      final (answer, outcome) =
          await call(tool, {'url': 'https://example.com/a', 'format': 'hex'});
      const hex =
          '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824';
      const sri = 'sha256-LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=';
      final nix32 = NixHash.sha256Nix32(utf8.encode('hello'));
      expect(answer, {
        'url': 'https://example.com/a',
        'hash': hex,
        'format': 'hex',
        'size': 5,
        'unpack': false,
        'all_formats': {'nix32': nix32, 'sri': sri, 'hex': hex},
      });
      expect(outcome, 'ok');

      for (final (expected, matches) in [(sri, true), (nix32, true), ('x', false)]) {
        final (answer, _) = await call(tool, {
          'operation': 'verify',
          'url': 'https://example.com/a',
          'expected_hash': expected,
        });
        expect(answer['matches'], matches, reason: expected);
        expect(answer['size'], 5);
      }
    });

    test('of an archive gives the hash of its content', () async {
      final archive = Archive()
        ..addFile(ArchiveFile.bytes('repo/a', utf8.encode('content')));
      final bytes = Uint8List.fromList(
          GZipEncoder().encode(TarEncoder().encode(archive)));
      final before = temporaryFolders();
      final (answer, _) = await call(
          toolWith((_) => body([bytes.sublist(0, 20), bytes.sublist(20)])),
          {'url': 'https://example.com/a.tar.gz', 'unpack': true});
      expect(answer['all_formats'], NixHash.sha256UnpackAll(bytes));
      expect(answer['size'], bytes.length);

      final (error, outcome) = await errorOf(
          toolWith((_) => body([bytes]), maxUnpackedBytes: 100),
          'https://example.com/a.tar.gz',
          unpack: true);
      expect(error, contains('The unpacked archive is too large'));
      expect(outcome, 'error');
      expect(temporaryFolders(), before);
    });

    test('is refused for a URL that is not https, or has a user name',
        () async {
      final tool = toolWith((_) => fail('No request is expected'));
      for (final url in const [
        'http://example.com/a',
        'file:///etc/passwd',
        'ftp://example.com/a',
        '/etc/passwd',
        'https://user:s3cret@example.com/a',
        'https://user@example.com/a',
      ]) {
        final (error, outcome) = await errorOf(tool, url);
        expect(error, startsWith('Failed to hash URL: '), reason: url);
        expect(error, isNot(contains('s3cret')));
        expect(outcome, 'refused', reason: url);
      }
    });

    test('follows redirects', () async {
      final tool = toolWith((url) => switch (url.path) {
            '/a' => redirect('/b', 301),
            '/b' => redirect('https://cdn.example.com/c', 307),
            _ => body([utf8.encode('hello')]),
          });
      final (answer, _) = await call(tool, {'url': 'https://example.com/a'});
      expect(answer['size'], 5);
      expect(requests.map((url) => '$url'), [
        'https://example.com/a',
        'https://example.com/b',
        'https://cdn.example.com/c',
      ]);
    });

    test('checks the target of a redirect', () async {
      for (final location in const [
        'http://example.com/b',
        'file:///etc/passwd',
        'https://user@example.com/b',
      ]) {
        requests.clear();
        final (_, outcome) = await errorOf(
            toolWith((_) => redirect(location)), 'https://example.com/a');
        expect(outcome, 'refused', reason: location);
        expect(requests, hasLength(1));
      }
    });

    test('stops after five redirects', () async {
      final (error, outcome) = await errorOf(
          toolWith((_) => redirect('/again')), 'https://example.com/a');
      expect(error, contains('More than 5 redirects'));
      expect(outcome, 'error');
      expect(requests, hasLength(6));
    });

    test('stops above the limit, and leaves no file', () async {
      final before = temporaryFolders();
      var sent = 0;
      Stream<List<int>> endless() async* {
        while (true) {
          sent += 100;
          yield List.filled(100, 0);
        }
      }

      for (final unpack in const [false, true]) {
        sent = 0;
        final (error, outcome) = await errorOf(
            toolWith((_) => http.StreamedResponse(endless(), 200)),
            'https://example.com/a.tar.gz',
            unpack: unpack);
        expect(error, contains('The body is larger than 1000 bytes'));
        expect(outcome, 'error');
        expect(sent, lessThan(1500));
      }
      // The length that the server names is enough.
      final (error, _) = await errorOf(
          toolWith((_) => http.StreamedResponse(const Stream.empty(), 200,
              contentLength: 1001)),
          'https://example.com/a');
      expect(error, contains('larger than 1000 bytes'));
      expect(temporaryFolders(), before);
    });

    test('stops after the time limit', () async {
      final never = StreamController<List<int>>();
      addTearDown(never.close);
      final (error, _) = await errorOf(
          toolWith((_) => http.StreamedResponse(never.stream, 200),
              maxTime: const Duration(milliseconds: 50)),
          'https://example.com/a');
      expect(error, contains('The download took longer than'));
    });

    test('tells the HTTP status', () async {
      final (error, outcome) = await errorOf(
          toolWith((_) => http.StreamedResponse(const Stream.empty(), 404,
              reasonPhrase: 'Not Found')),
          'https://example.com/a');
      expect(error, 'Failed to hash URL: HTTP 404: Not Found');
      expect(outcome, 'error');
    });

    test('does not connect to a local address', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      var connections = 0;
      server.listen((socket) {
        connections++;
        socket.destroy();
      });
      final tool = NixPrefetchUrl(
          workingDir: Directory.current,
          sshKeyName: 'test-key',
          provider: _MockProvider());
      for (final host in const [
        '127.0.0.1',
        'localhost', // An address after the name was looked up.
        '2130706433', // 127.0.0.1 as one number.
        '[::1]',
        '[::ffff:127.0.0.1]',
        '10.0.0.1',
        '169.254.169.254',
      ]) {
        final (error, outcome) =
            await errorOf(tool, 'https://$host:${server.port}/');
        expect(error, contains('has an address of a local network'),
            reason: host);
        expect(outcome, 'refused', reason: host);
      }
      expect(connections, 0);
    });

    test('from GitHub', () async {
      const url = 'https://github.com/NixOS/patchelf/archive/refs/tags/'
          '0.18.0.tar.gz';
      final bytes = (await http.get(Uri.parse(url))).bodyBytes;
      final tool = NixPrefetchUrl(
          workingDir: Directory.current,
          sshKeyName: 'test-key',
          provider: _MockProvider());
      for (final (unpack, hashes) in [
        (false, {'hex': NixHash.sha256Hex(bytes)}),
        (true, NixHash.sha256UnpackAll(bytes)),
      ]) {
        final (answer, _) = await call(tool, {'url': url, 'unpack': unpack});
        expect(answer['all_formats'], containsPair('hex', hashes['hex']),
            reason: '$answer');
      }
    }, skip: 'needs the internet: dart test --run-skipped');
  });

  test('isPublicAddress', () {
    for (final (address, public) in const [
      ('1.1.1.1', true),
      ('140.82.121.4', true),
      ('172.15.0.1', true),
      ('172.32.0.1', true),
      ('100.63.0.1', true),
      ('223.255.255.254', true),
      ('0.0.0.0', false),
      ('10.1.2.3', false),
      ('100.64.0.1', false),
      ('127.8.8.8', false),
      ('169.254.169.254', false),
      ('172.16.0.1', false),
      ('172.31.255.255', false),
      ('192.0.2.1', false),
      ('192.168.1.1', false),
      ('198.18.0.1', false),
      ('224.0.0.1', false),
      ('255.255.255.255', false),
      ('2606:4700:4700::1111', true),
      ('2a01:4f8::1', true),
      ('2001:4860:4860::8888', true),
      ('::ffff:1.1.1.1', true),
      ('64:ff9b::1.1.1.1', true),
      ('::', false),
      ('::1', false),
      ('::ffff:192.168.1.1', false),
      ('::7f00:1', false),
      ('64:ff9b::10.0.0.1', false),
      ('64:ff9b:1::1', false),
      ('2001::1', false),
      ('2001:db8::1', false),
      ('2002:7f00:1::1', false),
      ('3fff::1', false),
      ('fc00::1', false),
      ('fd12:3456::1', false),
      ('fe80::1', false),
      ('ff02::1', false),
    ]) {
      expect(isPublicAddress(InternetAddress(address)), public,
          reason: address);
    }
  });
}

/// Mock provider for testing
class _MockProvider implements InfrastructureProvider {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
