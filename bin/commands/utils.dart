import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:dotenv/dotenv.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/providers/providers.dart';
import 'package:nix_infra/secret_codec.dart';
import 'package:nix_infra/secrets.dart';
import 'package:nix_infra/ssh_key_map.dart' show kSshKeyMapPathEnv;
import 'package:nix_infra/types.dart';

/// Asks for [label] and shows what is typed. Not for a secret: use
/// [readPassword].
String readInput(String label, bool batch) {
  // TODO: Consider using (interact)[https://github.com/frencojobs/interact] for input
  String? inp;
  if (!batch) {
    stdout.write('Enter $label: ');
    inp = stdin.readLineSync();
  }

  if (inp == null || inp == '') {
    echo('ERROR! You may not leave $label null or empty');
    exit(2);
  }

  return inp;
}

enum ReadPasswordEnum { caRoot, caIntermediate, secrets }

final caPasswordLabel = {
  ReadPasswordEnum.caRoot: 'CA root',
  ReadPasswordEnum.caIntermediate: 'CA Intermediate',
  ReadPasswordEnum.secrets: 'secrets',
};

/// Asks for an existing password, once. What is typed in a terminal is not
/// shown; from a pipe one line is read.
String readPassword(ReadPasswordEnum type, bool batch) {
  // TODO: Consider using (interact)[https://github.com/frencojobs/interact] for input
  String? pwd;
  if (!batch) {
    pwd = _readHiddenLine('Enter ${caPasswordLabel[type]} password: ');
  }

  if (pwd == null || pwd == '') {
    echo('ERROR! ${caPasswordLabel[type]} password cannot be null or empty');
    exit(2);
  }

  return pwd;
}

/// Asks for a password that is set now, as [readPassword].
///
/// In a terminal it is asked twice, until both are the same: a typing error
/// is not visible, and would lock the user out. From a pipe one line is read.
String readNewPassword(ReadPasswordEnum type, bool batch) {
  while (true) {
    final pwd = readPassword(type, batch);
    if (!stdin.hasTerminal) return pwd;
    if (_readHiddenLine('Repeat ${caPasswordLabel[type]} password: ') == pwd) {
      return pwd;
    }
    echo('The passwords are not the same, try again');
  }
}

/// Writes [prompt] and reads a line from stdin. In a terminal the line is
/// not shown, and the echo mode is restored afterwards, also on an error and
/// on Ctrl-C (exit code 130).
String? _readHiddenLine(String prompt) {
  if (!stdin.hasTerminal) {
    stdout.write(prompt);
    return stdin.readLineSync();
  }

  final echoMode = stdin.echoMode;
  _watchInterrupt(echoMode);
  try {
    stdin.echoMode = false;
    stdout.write(prompt);
    return stdin.readLineSync();
  } finally {
    stdin.echoMode = echoMode;
    stdout.writeln(); // The line break that was typed is not shown either.
  }
}

/// Starts [_restoreEchoOnInterrupt], and stops it when the event loop runs
/// again, so when the prompt is done.
///
/// It needs its own isolate: `readLineSync` blocks this one, so a listener
/// here would not run before the line is complete, and Ctrl-C would do
/// nothing.
void _watchInterrupt(bool echoMode) {
  final port = RawReceivePort();
  port.handler = (SendPort stop) {
    stop.send(null);
    port.close();
  };
  unawaited(Isolate.spawn(_restoreEchoOnInterrupt, (port.sendPort, echoMode))
      // Without the watcher Ctrl-C still ends the program.
      .then((_) {}, onError: (_) => port.close()));
}

/// The isolate of [_watchInterrupt]: on Ctrl-C it sets the echo mode of the
/// terminal to the second value of [args] and exits with 130. It sends a port
/// to the first value of [args]; a message to that port ends it.
void _restoreEchoOnInterrupt((SendPort, bool) args) {
  final (started, echoMode) = args;
  final interrupts = ProcessSignal.sigint.watch().listen((_) {
    stdin.echoMode = echoMode;
    stdout.writeln();
    exit(130);
  });
  final stop = ReceivePort();
  stop.listen((_) {
    interrupts.cancel();
    stop.close();
  });
  started.send(stop.sendPort);
}

/// Whether the files key of [workingDir] is set by the command that asks for
/// it: no secret file there needs a key yet.
bool isNewSecretsPassword(Directory workingDir) =>
    !listSecretFiles(workingDir).any((row) =>
        row.secretFormat == SecretFileFormat.v2 ||
        row.secretFormat == SecretFileFormat.opensslSalted);

/// Whether [env] gives the files key, so [getSecretsPassword] does not ask.
bool hasSecretsPassword(DotEnv env) =>
    ['SECRETS_PASS', 'SECRETS_PWD'].any((name) => env[name]?.isNotEmpty ?? false);

/// The files key: `SECRETS_PASS` of [env], else `SECRETS_PWD` (deprecated),
/// else asked for. With [isNew] (see [isNewSecretsPassword]) it is asked for
/// twice.
String getSecretsPassword(DotEnv env, bool batch, {bool isNew = false}) {

  // 1. Check SECRETS_PASS first (preferred)
  final fromPass = env['SECRETS_PASS'];
  if (fromPass != null && fromPass.isNotEmpty) {
    return fromPass;
  }

  // 2. Check SECRETS_PWD (deprecated fallback)
  final fromPwd = env['SECRETS_PWD'];
  if (fromPwd != null && fromPwd.isNotEmpty) {
    stderr.writeln(
        'WARNING: SECRETS_PWD is deprecated, use SECRETS_PASS instead');
    return fromPwd;
  }

  // 3. Fall back to interactive prompt
  return isNew
      ? readNewPassword(ReadPasswordEnum.secrets, batch)
      : readPassword(ReadPasswordEnum.secrets, batch);
}

/// The SSH key name of a command: --ssh-key of the parent command, else a
/// non-empty SSH_KEY of [env].
///
/// [parentArgs] are the parsed arguments of the parent command (fleet,
/// cluster, etcd, registry). They may be null, and a parent without an
/// `ssh-key` option counts as "option not given". An empty value counts as
/// not set, both for the option and for `SSH_KEY`.
///
/// Without a name:
/// - [requireName] true (provision: the command gives the name to the
///   cloud provider): throws a readable Exception, also when
///   SSH_KEY_MAP_PATH is set.
/// - `SSH_KEY_MAP_PATH` set (not empty): returns `''`. The command only
///   connects, and the key map gives the key of the machines it names
///   (docs/design/ssh_agent_keys.md §3).
/// - Otherwise: throws a readable Exception that names the ways to
///   configure a key.
String resolveSshKeyName(ArgResults? parentArgs, DotEnv env,
    {bool requireName = false}) {
  final fromOption = parentArgs?.options.contains('ssh-key') == true
      ? parentArgs!['ssh-key'] as String?
      : null;
  if (fromOption != null && fromOption.isNotEmpty) {
    return fromOption;
  }

  final fromEnv = env['SSH_KEY'];
  if (fromEnv != null && fromEnv.isNotEmpty) {
    return fromEnv;
  }

  if (requireName) {
    throw Exception('No SSH key configured. Set SSH_KEY in .env or the '
        'environment, or pass --ssh-key=<name>. This command gives the key '
        'name to the cloud provider.');
  }

  final keyMapPath = env[kSshKeyMapPathEnv]?.trim();
  if (keyMapPath != null && keyMapPath.isNotEmpty) {
    return '';
  }

  throw Exception('No SSH key configured. Set SSH_KEY in .env or the '
      'environment, or pass --ssh-key=<name>.');
}

/// The parsed arguments that hold the option [name] for the subcommand
/// [command]: those of the nearest ancestor where [name] was given on the
/// command line, else those of the nearest ancestor that declares [name]
/// (its default applies). Null when no ancestor declares [name].
///
/// The `etcd` group is mounted twice, as `nix-infra etcd` and as
/// `nix-infra cluster etcd`, and declares its own `-d`, `--ssh-key` and
/// `--env`. Reading only `parent.argResults` (the etcd group) dropped the
/// options of `cluster -d <dir> --ssh-key=<k> etcd nodes …`. With this
/// helper they reach the subcommand, and an option given to `etcd` still
/// wins; so does one written after the subcommand name, which the args
/// parser stores on the nearest command that declares it (the etcd group).
ArgResults? ancestorArgsWithOption(Command command, String name) {
  ArgResults? declaredBy;
  for (Command? c = command.parent; c != null; c = c.parent) {
    final args = c.argResults;
    // argParser, not args.options: ArgResults.options leaves out an option
    // without a default that was not given, and wasParsed throws for a name
    // that the parser does not declare.
    if (args == null || !c.argParser.options.containsKey(name)) continue;
    if (args.wasParsed(name)) return args;
    declaredBy ??= args;
  }
  return declaredBy;
}

/// The names in [value], which are separated by spaces, each once. Throws an
/// [Exception] that names [what], the option, when there is none.
List<String> splitNames(String? value, {required String what}) {
  final names = {
    for (final name in (value ?? '').split(' '))
      if (name.isNotEmpty) name,
  };
  if (names.isEmpty) throw Exception('No names in $what');
  return names.toList();
}

/// [node] for the list of a question: its name, address and provider.
String describeNode(ClusterNode node, InfrastructureProvider provider) =>
    '${node.name} (${node.ipAddr}, ${provider.providerName})';

/// Prints [affected], one per line, and asks [txt]. Every answer other than
/// `y` or `yes` ends the program with exit code 1.
///
/// [affected] names what the command changes. The caller prints a heading
/// for it first. With [batch] it is printed too, but nothing is asked.
///
/// Throws an [Exception] that names `--batch` when stdin is not a terminal:
/// then nobody can answer.
void areYouSure(String txt, bool batch, {List<String> affected = const []}) {
  for (final item in affected) {
    echo('  $item');
  }
  if (batch) return;

  if (!stdin.hasTerminal) {
    throw Exception('This command asks for a confirmation, but there is no '
        'terminal to answer in. Nothing was changed. Pass --batch to run it '
        'without the question.\nThe question was: $txt');
  }

  // TODO: Consider using (interact)[https://github.com/frencojobs/interact] for input
  stdout.write('$txt [y/n] ');
  final answer = stdin.readLineSync()?.trim();
  if (answer != 'y' && answer != 'yes') {
    echo('Aborted');
    exit(1);
  }
}

String prefixWithNodeName(String nodeName, String inp) {
  final tmp = inp.split('\n');
  final outp = tmp.map((str) => '$nodeName: $str');
  return outp.join('\n');
}
