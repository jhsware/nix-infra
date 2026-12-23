import 'dart:convert';
import 'dart:io';

/// Runs the local program [program] with [arguments] and waits for it.
///
/// No shell reads the arguments, so a value in them needs no quoting. A
/// secret belongs in [environment], which is added to the environment of
/// nix-infra: every user of the computer can list the arguments of a program.
///
/// The program gets no input: it cannot ask a question on stdin. (A program
/// that opens the terminal itself, as `ssh-keygen` does for a passphrase,
/// still can.)
///
/// Prints a `§` for each piece of output as a sign of progress. With [debug]
/// it prints the command and all of its output instead.
///
/// Throws an [Exception] with the exit status and the stderr of the program
/// when it fails, and a [ProcessException] when it cannot be started.
Future<void> runLocal(
  String program,
  List<String> arguments, {
  Map<String, String>? environment,
  bool debug = false,
}) async {
  if (debug) stdout.writeln('\$ $program ${jsonEncode(arguments)}');
  final process =
      await Process.start(program, arguments, environment: environment);
  process.stdin.done.ignore();
  process.stdin.close().ignore();

  const decoder = Utf8Decoder(allowMalformed: true);
  final errors = StringBuffer();
  await Future.wait([
    process.stdout
        .transform(decoder)
        .forEach((text) => stdout.write(debug ? text : '§')),
    process.stderr.transform(decoder).forEach((text) {
      errors.write(text);
      if (debug) stderr.write(text);
    }),
  ]);

  final exitCode = await process.exitCode;
  if (exitCode != 0) {
    final command = [program, ...arguments.take(1)].join(' ');
    final text = '$errors'.trim();
    throw Exception(
        '`$command` failed (exit $exitCode)${text.isEmpty ? '' : ':\n$text'}');
  }
}
