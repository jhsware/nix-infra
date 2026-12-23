// Run by known_hosts_ssh_test.dart as a program of its own, so that its PATH
// can have an `ssh` that adds options: runs a command with runSsh.
//
// Arguments: the project folder, the name of the HostKeyMode, the command.
// Writes what happened to stdout as JSON.
import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/known_hosts.dart';
import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/types.dart';

Future<void> main(List<String> args) async {
  final [project, mode, command] = args;
  final output = StringBuffer();
  final errors = StringBuffer();
  final printed = <String>[];
  hostKeyMode = HostKeyMode.values.byName(mode);
  hostKeySink = printed.add;
  int? status;
  Object? error;
  try {
    status = await runSsh(Directory(project),
        ClusterNode('local', '127.0.0.1', 1, 'test-key'), command,
        onStdout: output.write, onStderr: errors.write);
  } catch (e) {
    error = e;
  }
  stdout.write(jsonEncode({
    'status': status,
    'output': '$output',
    'errors': '$errors',
    'printed': printed,
    'error': error == null ? null : '${error.runtimeType}: $error',
  }));
}
