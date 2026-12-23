import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:nix_infra/escape.dart';

// A download from a URL that the caller of an MCP tool chose
// (docs/SECURITY.md, "nix-prefetch-url"): over https, from a public address,
// with a limit for the size and the time.

/// A download that did not work. [message] is the reason.
class DownloadException implements Exception {
  const DownloadException(this.message, {this.isRefusal = false});

  final String message;

  /// Whether the rules of this file refuse the URL, or one that it leads to.
  final bool isRefusal;

  @override
  String toString() => message;
}

const _maxRedirects = 5;

/// Gets the body of [url], and gives it to [onData] in parts.
///
/// Only `https` URLs without a user name are accepted, also as the target of
/// a redirect. A body of more than [maxBytes], and a download that takes
/// longer than [maxTime], is an error; [onData] may have got a part by then.
/// The bytes are counted as [onData] gets them: after a `Content-Encoding`
/// is undone.
///
/// [newClient] is for tests: [publicHttpClient] also refuses the addresses of
/// a local network.
Future<void> downloadHttps(
  String url,
  void Function(List<int> part) onData, {
  required int maxBytes,
  required Duration maxTime,
  http.Client Function() newClient = publicHttpClient,
}) async {
  final watch = Stopwatch()..start();
  Future<T> inTime<T>(Future<T> future) => future.timeout(
      maxTime - watch.elapsed,
      onTimeout: () => throw DownloadException(
          'The download took longer than ${maxTime.inSeconds} seconds'));

  final client = newClient();
  try {
    var uri = _checkUrl(Uri.parse(url));
    var response = await inTime(_get(client, uri));
    for (var redirects = 0; _isRedirect(response); redirects++) {
      if (redirects == _maxRedirects) {
        throw const DownloadException('More than $_maxRedirects redirects');
      }
      uri = _checkUrl(uri.resolve(response.headers['location']!));
      response = await inTime(_get(client, uri));
    }
    if (response.statusCode != 200) {
      throw DownloadException(
          'HTTP ${response.statusCode}: ${response.reasonPhrase}');
    }

    var size = response.contentLength ?? 0;
    void checkSize() {
      if (size <= maxBytes) return;
      throw DownloadException('The body is larger than $maxBytes bytes');
    }

    checkSize();
    size = 0;
    final parts = StreamIterator(response.stream);
    while (await inTime(parts.moveNext())) {
      size += parts.current.length;
      checkSize();
      onData(parts.current);
    }
  } finally {
    client.close(); // Also ends a request that still runs.
  }
}

Future<http.StreamedResponse> _get(http.Client client, Uri uri) =>
    client.send(http.Request('GET', uri)..followRedirects = false);

bool _isRedirect(http.StreamedResponse response) =>
    const {301, 302, 303, 307, 308}.contains(response.statusCode) &&
    response.headers.containsKey('location');

/// [uri], when a download from it is allowed.
Uri _checkUrl(Uri uri) {
  final shown = quoteForMessage('${uri.scheme}://${uri.host}');
  if (!uri.isScheme('https')) {
    throw DownloadException('Only https URLs are allowed, not $shown',
        isRefusal: true);
  }
  if (uri.userInfo.isNotEmpty) {
    throw DownloadException(
        'No user name or password is allowed in a URL: $shown',
        isRefusal: true);
  }
  if (uri.host.isEmpty) {
    throw const DownloadException('The URL names no host');
  }
  return uri;
}

/// A client that connects to public addresses only.
///
/// It connects to the address that was checked, so a name that has another
/// address the next time does not help. For the same reason it uses no proxy.
http.Client publicHttpClient() => IOClient(HttpClient()
  ..findProxy = ((_) => 'DIRECT')
  ..connectionFactory = (url, _, _) async {
    final socket = await _connectToPublic(url);
    return ConnectionTask.fromSocket(Future.value(socket), socket.destroy);
  });

Future<Socket> _connectToPublic(Uri url) async {
  final addresses = await InternetAddress.lookup(url.host);
  if (!addresses.every(isPublicAddress)) {
    throw DownloadException(
        'The host ${quoteForMessage(url.host)} has an address of a local '
        'network',
        isRefusal: true);
  }

  late Object lastError;
  for (final address in addresses) {
    Socket? socket;
    try {
      socket = await Socket.connect(address, url.port,
          timeout: const Duration(seconds: 10));
      // The certificate must be valid for the name in the URL.
      return await SecureSocket.secure(socket, host: url.host);
    } on IOException catch (e) {
      socket?.destroy();
      lastError = e;
    }
  }
  throw lastError;
}

/// Whether [address] is one of the public internet: not of this computer, a
/// private or link-local network, a multicast group, or a range that is
/// reserved (IANA special-purpose address registries).
bool isPublicAddress(InternetAddress address) {
  final bytes = address.rawAddress;
  if (bytes.length == 4) return _isPublicV4(bytes);
  if (bytes.length != 16) return false;

  bool startsWith(List<int> prefix) => [
        for (var i = 0; i < prefix.length; i++) bytes[i] == prefix[i],
      ].every((same) => same);

  // An IPv4 address in an IPv6 one: mapped (::ffff:0:0/96) and NAT64
  // (64:ff9b::/96).
  if (startsWith(const [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff]) ||
      startsWith(const [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0])) {
    return _isPublicV4(bytes.sublist(12));
  }
  // Global unicast is 2000::/3. Not in it: 2001::/23 (Teredo and other
  // protocols), 2001:db8::/32 and 3fff::/20 (documentation), 2002::/16 (6to4,
  // which holds an IPv4 address).
  return bytes[0] & 0xe0 == 0x20 &&
      !(startsWith(const [0x20, 0x01]) && bytes[2] < 2) &&
      !startsWith(const [0x20, 0x01, 0x0d, 0xb8]) &&
      !startsWith(const [0x20, 0x02]) &&
      !(startsWith(const [0x3f, 0xff]) && bytes[2] < 0x10);
}

bool _isPublicV4(List<int> bytes) {
  final [a, b, c, _] = bytes;
  return switch ((a, b, c)) {
    (0 || 10 || 127, _, _) => false,
    (100, >= 64 && < 128, _) => false, // Shared by the customers of a carrier.
    (169, 254, _) => false,
    (172, >= 16 && < 32, _) => false,
    (192, 168, _) => false,
    (192, 0, 0 || 2) => false,
    (198, 18 || 19, _) => false,
    (198, 51, 100) => false,
    (203, 0, 113) => false,
    (>= 224, _, _) => false, // Multicast, reserved, broadcast.
    _ => true,
  };
}
