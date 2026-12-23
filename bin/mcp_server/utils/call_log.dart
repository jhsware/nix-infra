import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';
import 'package:nix_infra/escape.dart';

// One line for each tool call of an MCP server: who was asked for what, and
// how it ended (docs/SECURITY.md, "Call Log").
//
// A line never holds a command, a path, a pattern, a text of a file or an
// answer: these can hold secrets. It holds the arguments `target` and
// `operation` only, as JSON text, so that a caller cannot write a line of
// their own.

/// How a tool call ended.
enum CallOutcome {
  ok,

  /// A check of the server refused the call, or a part of it.
  refused,

  /// The call failed, or a part of it.
  error,
}

/// The most characters of an argument that a line holds.
const maxLoggedArgument = 200;

const _callLogFlag = '--call-log=';

final _currentCall = Object();

/// What the tool has reported about the call that runs now.
class _Call {
  CallOutcome outcome = CallOutcome.ok;
}

/// Notes that a check refused the tool call that runs now, or a part of it.
/// The answer to the client stays as it is. Does nothing outside of a call.
void reportRefusal() => _call?.outcome = CallOutcome.refused;

/// Notes that the tool call that runs now failed, for an answer without
/// `isError`. A refusal of the same call stays. Does nothing outside of a
/// call.
void reportError() {
  final call = _call;
  if (call?.outcome == CallOutcome.ok) call!.outcome = CallOutcome.error;
}

_Call? get _call => Zone.current[_currentCall] as _Call?;

/// Writes the lines of the MCP server [server].
class CallLog {
  CallLog(this.server, this._sinks, {DateTime Function()? now})
      : _now = now ?? DateTime.now;

  final String server;
  final List<void Function(String line)> _sinks;
  final DateTime Function() _now;

  /// [callback] of the tool [tool], with a line after each call.
  ToolCallback wrap(String tool, ToolCallback callback) =>
      ({args, extra}) async {
        final call = _Call();
        final started = _now();
        final watch = Stopwatch()..start();
        try {
          final result = await runZoned(
              () async => await callback(args: args, extra: extra),
              zoneValues: {_currentCall: call});
          if (result.isError == true && call.outcome == CallOutcome.ok) {
            call.outcome = CallOutcome.error;
          }
          return result;
        } catch (_) {
          if (call.outcome == CallOutcome.ok) call.outcome = CallOutcome.error;
          rethrow;
        } finally {
          _write({
            'time': started.toUtc().toIso8601String(),
            'server': server,
            'tool': tool,
            'target': _logged(args?['target']),
            'operation': _logged(args?['operation']),
            'outcome': call.outcome.name,
            'ms': watch.elapsedMilliseconds,
          });
        }
      };

  void _write(Map<String, Object?> fields) {
    final line = _asciiJson(fields);
    for (final sink in _sinks) {
      sink(line);
    }
  }
}

/// The start of the argument [value], null when it was not given.
String? _logged(Object? value) => switch (value) {
      null => null,
      String() => String.fromCharCodes(value.runes.take(maxLoggedArgument)),
      _ => '(not a text)',
    };

/// [fields] as JSON on one line, with every character outside of printable
/// ASCII as `\uXXXX`: some programs also break a line at U+0085 or U+2028,
/// and a terminal acts on control characters.
String _asciiJson(Map<String, Object?> fields) =>
    jsonEncode(fields).replaceAllMapped(
        RegExp(r'[^\x20-\x7e]'),
        (match) => '\\u'
            '${match[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}');

/// The call log of the MCP server [server] with its start [arguments]: each
/// line goes to stderr, and to the file of `--call-log=<file>`.
///
/// Throws a [FormatException] when the file cannot be used.
CallLog callLogOf(String server, List<String> arguments) {
  String? path;
  for (final arg in arguments) {
    if (arg.startsWith(_callLogFlag)) path = arg.substring(_callLogFlag.length);
  }
  return CallLog(server, [
    // One write for each line, so that lines of two calls do not mix.
    (line) => stderr.write('$line\n'),
    if (path != null) _CallLogFile.open(path).add,
  ]);
}

/// [callLogOf], or `ERROR! <text>` on stderr and exit code 2.
CallLog callLogOrExit(String server, List<String> arguments) {
  try {
    return callLogOf(server, arguments);
  } on FormatException catch (e) {
    stderr.writeln('ERROR! ${e.message}');
    exit(2);
  }
}

/// The file of `--call-log`, open for the life of the server.
class _CallLogFile {
  _CallLogFile(this._file);

  final RandomAccessFile _file;

  /// Opens [path] to add lines, with the mode 0600.
  static _CallLogFile open(String path) {
    Never refuse(String reason) => throw FormatException(
        '$_callLogFlag${quoteForMessage(path)}: $reason');

    if (path.isEmpty) refuse('the name of a file is missing');
    if (path.contains(RegExp(r'[\x00-\x1F\x7F]'))) {
      refuse('it contains a control character');
    }
    final file = File(path).absolute;
    final type = FileSystemEntity.typeSync(file.path);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      refuse('it is not a file');
    }

    // dart:io cannot set the mode of a new file. The umask makes it 0600 from
    // the start; the chmod is for a file that was there.
    final made = Process.runSync('/bin/sh', [
      '-c',
      r'umask 077 && : >> "$1" && chmod 600 "$1"',
      'sh',
      file.path,
    ]);
    if (made.exitCode != 0) {
      refuse('it cannot be opened for writing, or its mode cannot be set '
          '(${quoteForMessage('${made.stderr}'.trim().split(': ').last)})');
    }
    try {
      final log = _CallLogFile(file.openSync(mode: FileMode.append));
      log._append(const []);
      return log;
    } on FileSystemException catch (e) {
      refuse('it cannot be opened for writing (${e.osError?.message})');
    }
  }

  void add(String line) {
    try {
      _append(utf8.encode('$line\n'));
    } on FileSystemException catch (e) {
      // The line is on stderr, and the answer of the tool must not be lost.
      stderr.writeln('WARNING: The file of --call-log cannot be written: '
          '${e.osError?.message}');
    }
  }

  /// Adds [bytes] at the end. Another server may write to the same file, and
  /// dart:io looks for the end only when it opens the file.
  void _append(List<int> bytes) {
    _file.lockSync(FileLock.blockingExclusive);
    try {
      _file.setPositionSync(_file.lengthSync());
      _file.writeFromSync(bytes);
    } finally {
      _file.unlockSync();
    }
  }
}
