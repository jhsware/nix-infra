// Run by deploy_secret_test.dart as a program of its own, so that its PATH
// can have a fake `ssh`: deploys the secret named by the first argument, with
// the value on stdin, to a node.
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/types.dart';

/// deploySecretOnRemote takes a client and does not use it.
class _NoClient implements SSHClient {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

Future<void> main(List<String> args) async {
  final secret = await utf8.decodeStream(stdin);
  try {
    await deploySecretOnRemote(Directory('/project'), args.single, secret,
        ClusterNode('web-1', '192.0.2.1', 1, 'test-key'),
        sshClient: _NoClient());
  } catch (e) {
    stdout.write(e);
    exitCode = 1;
  }
}
