// Every call in lib/ and bin/ that starts a program, on this computer or on
// a node, is on a list here, with the reason why it is safe.
//
// Names of nodes, secrets and tests can hold any printable character, so a
// value that is put into a command without quotes is a command of its own. A
// new call, and a call that got another command, fails this test until
// somebody has looked at it.
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// Functions that take a command or a program: each use of one counts, also
/// without a call (`runRemote = runCommandOverSsh`). A new function with a
/// command as parameter belongs here.
const _functions = {
  // On a node.
  'runCommandOverSsh', 'runCommandOverSshWithStatus', 'runWithResult', //
  'runWithStatus', '_runWithLimits', 'runOrThrow', 'runSsh', '_runStep',
  'runRemote', 'runOnTargets',
  // On this computer.
  'runLocal', 'readLocal', 'streamCommand', '_streamCommand', 'runCommand', //
  'Script', 'Shell', 'runExecutableArguments',
};

/// Methods that count for every object: `sshClient.run(...)`.
const _methods = {'run', 'execute', 'shell'};

/// Methods that count for the class `Process`.
const _processMethods = {'run', 'runSync', 'start'};

/// A use of one of the functions above. [code] is the call without its named
/// arguments, on one line.
typedef _CallSite = ({String file, String inside, String code});

/// The command is a text without values.
const _fixed = 'fixed text';

/// The command is the parameter of the function: its callers are on the list
/// too, because the function is one of [_functions] or [_methods].
const _passedOn = 'passes on the command of its caller';

/// A local program gets its arguments as a list, without a shell.
const _noShell = 'argument list, no shell';

const List<(String file, String inside, String code, String why)> _reviewed = [
  // The command line.
  (
    'bin/commands/etcd.dart',
    'runEtcdCtlCommand',
    r'runCommandOverSsh',
    'the default of runRemote',
  ),
  (
    'bin/commands/etcd.dart',
    'runEtcdCtlCommand',
    r'runRemote(workingDir, node, cmdScript)',
    'etcdctlCommand quotes the node name and each argument',
  ),
  (
    'bin/commands/shared.dart',
    'run',
    r"runCommandOverSshWithStatus(workingDir, node, 'nix-collect-garbage -d')",
    _fixed,
  ),
  (
    'bin/commands/shared.dart',
    'run',
    r"runCommandOverSshWithStatus(workingDir, node, 'nixos-rebuild switch --rollback')",
    _fixed,
  ),
  (
    'bin/commands/shared.dart',
    'run',
    r'runCommandOverSshWithStatus(workingDir, node, cmd)',
    'the command `cmd`: sends what the operator typed, for the shell',
  ),
  (
    'bin/nix_infra.dart',
    'main',
    r'cmd.run(arguments)',
    'not a program: the CommandRunner of package args',
  ),

  // The MCP server.
  (
    'bin/mcp_server/cscli.dart',
    'callback',
    r"runOnTargets(args?['target'], CscliCommandParser.buildCommand(parsed))",
    'buildCommand quotes the words that the parser allowed',
  ),
  (
    'bin/mcp_server/etcd.dart',
    'callback',
    r'runRemote',
    'given to runEtcdCtlCommand',
  ),
  (
    'bin/mcp_server/filesystem.dart',
    '_searchWithGrep',
    r"Process.run('grep', args)",
    '$_noShell; the pattern is after -e and the folder after --',
  ),
  (
    'bin/mcp_server/journalctl.dart',
    'callback',
    r"runOnTargets(args?['target'], JournalctlCommandParser.buildCommand(parsed))",
    'buildCommand quotes the words that the parser allowed',
  ),
  (
    'bin/mcp_server/node_command_tool.dart',
    'constructor',
    r'runCommandOverSsh',
    'the default of runRemote',
  ),
  (
    'bin/mcp_server/node_command_tool.dart',
    'runOnTargets',
    r'runRemote(workingDir, node, command)',
    _passedOn,
  ),
  (
    'bin/mcp_server/remote_command.dart',
    'callback',
    r"runOnTargets(args?['target'], command)",
    'buildRemoteCommand quotes the words that its rules allow',
  ),
  (
    'bin/mcp_server/system_stats.dart',
    'constructor',
    r'runCommandOverSsh',
    'the default of runRemote',
  ),
  (
    'bin/mcp_server/system_stats.dart',
    'callback',
    r'runRemote(workingDir, node, command)',
    'one of the fixed texts of SystemStatsCommands',
  ),
  (
    'bin/mcp_server/systemctl.dart',
    'callback',
    r"runOnTargets(args?['target'], SystemctlCommandParser.buildCommand(parsed))",
    'buildCommand quotes the words that the parser allowed',
  ),
  (
    'bin/mcp_server/test_environment.dart',
    '_startOperation',
    r'_streamCommand(workingDir, cmd, withTestTarget(scriptEnvironment, target))',
    'the only value is the operation, one of three fixed words',
  ),
  (
    'bin/mcp_server/test_environment.dart',
    '_streamCommand',
    r"Process.start('/bin/sh', ['-c', cmd])",
    _passedOn,
  ),
  (
    'bin/mcp_server/test_runner.dart',
    '_startOperation',
    r'streamCommand(workingDir, command)',
    'runTestsCommand quotes the test name',
  ),
  (
    'bin/mcp_server/test_runner.dart',
    'runTest',
    r"streamCommand(workingDir, runTestsCommand('run', name))",
    'runTestsCommand quotes the test name',
  ),
  (
    'bin/mcp_server/test_runner.dart',
    'resetTestCluster',
    r"streamCommand(workingDir, runTestsCommand('reset', name))",
    'runTestsCommand quotes the test name',
  ),
  (
    'bin/mcp_server/test_runner.dart',
    'streamCommand',
    r"Process.start('/bin/sh', ['-c', cmd])",
    _passedOn,
  ),
  (
    'bin/mcp_server/test_runner.dart',
    'runCommand',
    r'Shell()',
    'for the next entry',
  ),
  (
    'bin/mcp_server/test_runner.dart',
    'runCommand',
    r'shell.run(cmd)',
    '$_passedOn; only tests call it',
  ),
  (
    'bin/mcp_server/utils/call_log.dart',
    'open',
    r"""Process.runSync('/bin/sh', ['-c', r'umask 077 && : >> "$1" && chmod 600 "$1"', 'sh', file.path])""",
    '$_fixed; the path is an argument of the script',
  ),

  // The library.
  (
    'lib/certificate_info.dart',
    'readCertificate',
    r"readLocal('openssl', ['x509', '-in', file.path, '-noout', '-subject', '-nameopt', 'sep_multiline,sname,utf8', '-enddate', '-serial', '-text'])",
    '$_noShell; the path is the value of an option',
  ),
  (
    'lib/certificate_renewal.dart',
    '_runStep',
    r'access.run(script)',
    _passedOn,
  ),
  (
    'lib/certificate_renewal.dart',
    'renewNode',
    r'_runStep(access, scripts.prepare)',
    'CertificateFileScripts quotes each name',
  ),
  (
    'lib/certificate_renewal.dart',
    'renewNode',
    r'_runStep(access, scripts.replace)',
    'CertificateFileScripts quotes each name',
  ),
  (
    'lib/certificate_renewal.dart',
    'renewNode',
    r'_runStep(access, scripts.cleanUp)',
    'CertificateFileScripts quotes each name',
  ),
  (
    'lib/certificate_renewal.dart',
    '_activate',
    r"_runStep(access, shellCommand(['systemctl', 'restart', ...direct]))",
    'shellCommand quotes each argument; the units are fixed names',
  ),
  (
    'lib/certificate_renewal.dart',
    '_unitsOf',
    r'access.run(certificateUnitsScript(certsDir))',
    '$_fixed; the folder is quoted',
  ),
  (
    'lib/certificate_renewal.dart',
    '_problemOf',
    r"accessTo(etcdNode).run(etcdctlCommand(etcdNode.name, [etcdEndpointOption(etcdNode), 'endpoint', 'health', '--cluster']))",
    'etcdctlCommand quotes the node name and each argument',
  ),
  (
    'lib/certificate_renewal.dart',
    '_activate',
    r'access.run(command)',
    'nixosRebuildCommand: $_fixed',
  ),
  (
    'lib/certificate_renewal.dart',
    '_undo',
    r'access.run(replaced ? scripts.putBack : scripts.cleanUp)',
    'CertificateFileScripts quotes each name',
  ),
  (
    'lib/certificates.dart',
    'createCertificateAuthority',
    r'runLocal(program, arguments)',
    _noShell,
  ),
  (
    'lib/certificates.dart',
    'run',
    r'runLocal(program, arguments)',
    _noShell,
  ),
  (
    'lib/certificates.dart',
    'renewCerts',
    r"readLocal('openssl', ['verify', '-CAfile', issuer.chainFile.path, certFile.path])",
    '$_noShell; the path is in the CA folder',
  ),
  (
    'lib/cluster_node.dart',
    'bootstrapNetrcOnRemote',
    r'runOrThrow(sshClient, buildNetrcBootstrapScript(netrcSecretNames))',
    'buildNetrcBootstrapScript quotes the secret names',
  ),
  (
    'lib/cluster_node.dart',
    'registerClusterNode',
    r'runOrThrow(sshClient, command)',
    'registerNodeCommand: etcdctlCommand quotes each argument',
  ),
  (
    'lib/cluster_node.dart',
    'unregisterClusterNode',
    r'sshClient.run(script)',
    'unregisterNodeScript: etcdctlCommand quotes each argument',
  ),
  (
    'lib/cluster_node.dart',
    'triggerConfdUpdate',
    r"sshClient.run('systemctl restart confd')",
    _fixed,
  ),
  (
    'lib/docker_registry.dart',
    '_readImageId',
    r"Process.run('tar', ['-O', '-xf', File(file).absolute.path, 'manifest.json'])",
    _noShell,
  ),
  ('lib/docker_registry.dart', '_runStep', r'ssh.run(command)', _passedOn),
  (
    'lib/docker_registry.dart',
    'publishImageToRegistry',
    r"_runStep(ssh, registryNode, 'Loading the image', 'podman load')",
    _fixed,
  ),
  (
    'lib/docker_registry.dart',
    'publishImageToRegistry',
    r"_runStep(ssh, registryNode, 'Pushing the image to the registry', pushImageCommand(imageId, registryIp: registryIp, name: name, tag: tag))",
    'pushImageCommand quotes the image id and the reference',
  ),
  (
    'lib/docker_registry.dart',
    'publishImageToRegistry',
    r"_runStep(ssh, registryNode, 'Removing the loaded image', removeImageCommand(imageId))",
    'removeImageCommand quotes the image id',
  ),
  (
    'lib/docker_registry.dart',
    'listImagesInRegistry',
    r"_runStep(ssh, registryNode, 'Listing the images', searchImagesCommand(registryIp))",
    'searchImagesCommand quotes the address',
  ),
  (
    'lib/helpers.dart',
    'getOverlayMeshIps',
    r'sshClient.runWithResult(command)',
    'overlaySubnetsCommand: etcdctlCommand quotes each argument',
  ),
  (
    'lib/local_process.dart',
    'runLocal',
    r'Process.start(program, arguments)',
    _noShell,
  ),
  (
    'lib/local_process.dart',
    'readLocal',
    r'runLocal(program, arguments)',
    _passedOn,
  ),
  (
    'lib/nixos_upgrade.dart',
    'run',
    r'runCommandOverSshWithStatus(workingDir, node, command)',
    _passedOn,
  ),
  (
    'lib/nixos_upgrade.dart',
    'upgradeNode',
    r'access.run(command)',
    'upgradeCommands quotes the channel; the others are fixed texts',
  ),
  (
    'lib/nixos_upgrade.dart',
    'upgradeNode',
    r'access.run(upgradeCheckScript)',
    _fixed,
  ),
  (
    'lib/node_facts.dart',
    'readNodeFacts',
    r'runCommandOverSshWithStatus(workingDir, node, nodeFactsScript)',
    _fixed,
  ),
  (
    'lib/provision.dart',
    'installNixos',
    r"runSsh(workingDir, node, 'bash -s < /root/install.sh')",
    '$_fixed; buildInstallScript quotes the values in the script',
  ),
  (
    'lib/provision.dart',
    '_rebuildAfterReboot',
    r"runSsh(workingDir, node, 'nixos-rebuild switch --fast 2>/dev/null')",
    _fixed,
  ),
  (
    'lib/provision.dart',
    'rebootToNixos',
    r"runSsh(workingDir, node, 'reboot 2>/dev/null')",
    _fixed,
  ),
  (
    'lib/provision.dart',
    'rebuildNixos',
    r"runSsh(workingDir, node, 'nixos-rebuild switch --fast')",
    _fixed,
  ),
  (
    'lib/provision.dart',
    'nixosRebuild',
    r'runCommandOverSshWithStatus(workingDir, node, nixosRebuildCommand())',
    _fixed,
  ),
  (
    'lib/provision_plan.dart',
    'readNodeSystem',
    r'runCommandOverSshWithStatus(workingDir, node, readOsReleaseCommand)',
    _fixed,
  ),
  (
    'lib/secrets.dart',
    '_chmod',
    r"Process.run('chmod', [mode, path])",
    _noShell,
  ),
  (
    'lib/secrets.dart',
    'deploySecretOnRemote',
    r'runSsh(workingDir, node, encryptSecretCommand(secretName))',
    'encryptSecretCommand quotes the secret name',
  ),
  ('lib/ssh.dart', 'runWithStatus', r'sshClient.runWithResult(cmd)', _passedOn),
  ('lib/ssh.dart', 'runOrThrow', r'runWithStatus(sshClient, cmd)', _passedOn),
  (
    'lib/ssh.dart',
    '_runWithLimits',
    r'sshClient.execute(limited)',
    '$_passedOn, quoted as a whole for `sh -c`',
  ),
  (
    'lib/ssh.dart',
    'runCommandOverSsh',
    r'runCommandOverSshWithStatus(workingDir, node, cmd)',
    _passedOn,
  ),
  (
    'lib/ssh.dart',
    'runCommandOverSshWithStatus',
    r'runWithStatus(sshClient, cmd)',
    _passedOn,
  ),
  (
    'lib/ssh.dart',
    'runCommandOverSshWithStatus',
    r'_runWithLimits(sshClient, cmd)',
    _passedOn,
  ),
  (
    'lib/ssh.dart',
    'runActionScriptOverSsh',
    r'runOrThrow(sshClient, createActionFolderCommand(remoteDir))',
    'createActionFolderCommand quotes the folder',
  ),
  (
    'lib/ssh.dart',
    'runActionScriptOverSsh',
    r'runWithStatus(sshClient, actionCommand)',
    'runActionCommand quotes the folder and each argument',
  ),
  (
    'lib/ssh.dart',
    'runActionScriptOverSsh',
    r'sshClient.run(removeActionFolderCommand(remoteDir))',
    'removeActionFolderCommand quotes the folder',
  ),
  (
    'lib/ssh.dart',
    'getSshShell',
    r'sshClient.shell()',
    'a shell without a command',
  ),
  (
    'lib/ssh.dart',
    'openShellOverSsh',
    r'sshClient.shell()',
    'a shell without a command',
  ),
  (
    'lib/ssh.dart',
    'createSshKeyPair',
    r"runLocal('chmod', ['700', sshKeysDir.path])",
    _noShell,
  ),
  (
    'lib/ssh.dart',
    'createSshKeyPair',
    r"runLocal('ssh-keygen', ['-t', 'ed25519', '-N', '', '-C', email, '-f', sshKeyFile.path, if (!debug) '-q'])",
    '$_noShell; each value is the value of an option',
  ),
  (
    'lib/ssh_identity.dart',
    'run',
    r'Process.start(program, [...arguments, remoteCommand])',
    '$_passedOn; sshCommand checks the address of the node',
  ),
  ('lib/ssh_identity.dart', 'runSsh', r'ssh.run(remoteCommand)', _passedOn),
  (
    'lib/ssh_identity.dart',
    '_chmod600',
    r"Process.run('chmod', ['600', path])",
    _noShell,
  ),
];

class _CallSiteFinder extends RecursiveAstVisitor<void> {
  _CallSiteFinder(this.file);

  final String file;
  final List<_CallSite> found = [];

  void _add(AstNode node, String code) => found.add((
    file: file,
    inside: _declarationAround(node),
    code: code.replaceAll(RegExp(r'\s+'), ' '),
  ));

  bool _counts(String? target, String name) =>
      _functions.contains(name) ||
      (target != null && _methods.contains(name)) ||
      (target == 'Process' && _processMethods.contains(name));

  /// The name of the function or method of the file that holds [node].
  static String _declarationAround(AstNode node) {
    var name = '';
    for (AstNode? at = node; at != null; at = at.parent) {
      name = switch (at) {
        FunctionDeclaration() => at.name.lexeme,
        MethodDeclaration() => at.name.lexeme,
        ConstructorDeclaration() => 'constructor',
        _ => name,
      };
    }
    return name;
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.realTarget?.toSource();
    final name = node.methodName.name;
    if (_counts(target, name)) {
      final arguments = node.argumentList.arguments
          .where((argument) => argument is! NamedExpression)
          .map((argument) => argument.toSource());
      _add(
        node,
        '${target == null ? '' : '$target.'}$name(${arguments.join(', ')})',
      );
    }
    node.target?.accept(this);
    node.argumentList.accept(this);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    if (_counts(node.prefix.name, node.identifier.name)) {
      _add(node, node.toSource());
    }
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    if (_counts(node.realTarget.toSource(), node.propertyName.name)) {
      _add(node, node.toSource());
    }
    node.target?.accept(this);
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (_functions.contains(node.name) && node.parent is! Label) {
      _add(node, node.name);
    }
  }

  // Names in these are not uses.
  @override
  void visitComment(Comment node) {}
  @override
  void visitImportDirective(ImportDirective node) {}
  @override
  void visitExportDirective(ExportDirective node) {}
}

List<_CallSite> _callSites(String file, String source) {
  final finder = _CallSiteFinder(file);
  parseString(content: source, path: path.absolute(file)).unit.accept(finder);
  return finder.found;
}

/// [site] as an entry of [_reviewed].
String _entry(_CallSite site) {
  String literal(String text) => text.contains("'") ? 'r"$text"' : "r'$text'";
  return '  (\n'
      "    '${site.file}',\n"
      "    '${site.inside}',\n"
      '    ${literal(site.code)},\n'
      "    'why is it safe?',\n"
      '  ),';
}

void main() {
  test('every call that starts a program has been reviewed', () {
    final files = [
      for (final folder in ['lib', 'bin'])
        for (final entity in Directory(folder).listSync(recursive: true))
          if (entity is File && entity.path.endsWith('.dart')) entity.path,
    ]..sort();
    final unreviewed = [
      for (final file in files)
        ..._callSites(
          path.posix.joinAll(path.split(file)),
          File(file).readAsStringSync(),
        ),
    ];

    // The same call can be there twice: each needs its own entry.
    final gone = [
      for (final (file, inside, code, _) in _reviewed)
        if (!unreviewed.remove((file: file, inside: inside, code: code)))
          '  $file, $inside: $code',
    ];
    if (unreviewed.isNotEmpty) {
      fail(
        'These calls start a program and are not on the list of this test. '
        'Build the command with the helpers of lib/escape.dart: every value '
        'goes through shellQuote or shellCommand, and checkOperand when it '
        'stands alone. Then add an entry with the reason why it is safe:\n'
        '${unreviewed.map(_entry).join('\n')}',
      );
    }
    if (gone.isNotEmpty) {
      fail(
        'These entries of the list have no call any more:\n'
        '${gone.join('\n')}',
      );
    }
  });

  // A client that is created elsewhere accepts every host key.
  test('an SSHClient is only created where the host key is checked', () {
    final uses = [
      for (final folder in ['lib', 'bin'])
        for (final entity in Directory(folder).listSync(recursive: true))
          if (entity is File && entity.path.endsWith('.dart'))
            for (final line in entity.readAsLinesSync())
              if (RegExp(r'\bSSHClient(\(|\.new)').hasMatch(line))
                '${path.posix.joinAll(path.split(entity.path))}: '
                    '${line.trim()}',
    ];
    expect(uses, ['lib/ssh.dart: SSHClient(']);
  });

  test('the calls are found in every form, but not in comments', () {
    List<String> codes(String source) => [
      for (final site in _callSites('a.dart', source)) site.code,
    ];

    expect(
      codes('''
import 'b.dart' show runSsh;
/// See [runSsh].
void a() async {
  // runSsh(dir, node, 'x');
  runSsh(dir, node, 'x \$y',
      onStdout: print);
  client?.run('a');
  client..run('b')..close();
  (await connect()).execute(cmd);
  Process.start('sh', ['-c', cmd]);
  final start = Process.start;
  final f = client.run;
  g(runRemote: h, other: runLocal);
  stopwatch.start();
  run('own');
}
'''),
      [
        "runSsh(dir, node, 'x \$y')",
        "client.run('a')",
        "client.run('b')",
        '(await connect()).execute(cmd)',
        "Process.start('sh', ['-c', cmd])",
        'Process.start',
        'client.run',
        'runLocal',
      ],
    );
  });
}
