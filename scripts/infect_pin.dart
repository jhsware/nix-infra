// Downloads the scripts that `provision` runs as root, and shows their
// SHA-256. See RELEASING.md "Moving the pin of nixos-infect".
//
//   dart run scripts/infect_pin.dart
//     compares them with the pin in lib/nixos_infect.dart (exit code 1 when
//     one is different)
//   dart run scripts/infect_pin.dart <commit> <nix version>
//     shows the values for another pin
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:nix_infra/nixos_infect.dart';

Future<String> _sha256Of(String url) async {
  final response = await http.get(Uri.parse(url));
  if (response.statusCode != 200) {
    stderr.writeln('ERROR: $url: HTTP ${response.statusCode}');
    exit(1);
  }
  final hash = sha256.convert(response.bodyBytes).toString();
  print('$url\n  ${response.bodyBytes.length} bytes, SHA-256 $hash');
  return hash;
}

void main(List<String> args) async {
  if (args.isNotEmpty && args.length != 2) {
    stderr.writeln('Usage: infect_pin.dart [<commit> <nix version>]');
    exit(64);
  }
  final [commit, nixVersion] =
      args.isEmpty ? [pinnedInfectCommit, pinnedNixInstallerVersion] : args;
  final infect = await _sha256Of(infectScriptUrl(commit));
  final installer = await _sha256Of(nixInstallerUrl(nixVersion));
  if (args.isNotEmpty) return;

  if (infect != pinnedInfectSha256 || installer != pinnedNixInstallerSha256) {
    stderr.writeln('ERROR: not the SHA-256 in lib/nixos_infect.dart');
    exit(1);
  }
  print('Both are the SHA-256 in lib/nixos_infect.dart.');
}
