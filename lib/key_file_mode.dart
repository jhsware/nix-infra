import 'dart:io';

import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart' show stderrLog;

// The warning about a private key file or a key map that other users of the
// computer can access. nix-infra warns and goes on; the program `ssh` refuses
// such a private key file.

/// Where the warnings go: stderr, so that no output of a command and no
/// message of an MCP server is mixed with them. A test may replace it.
void Function(String message) keyFileWarningSink = stderrLog;

/// Whether a warning names the path of the file. An MCP server sets it to
/// false: its stderr names no path of a key (docs/design/ssh_agent_keys.md
/// §7).
bool keyFileWarningNamesPath = true;

/// The files that a warning was given for, by path.
final _warned = <String>{};

/// Warns when the file at [path] has a permission for its group or for
/// others, once for each file and process. [what] names the file without its
/// path, such as `key map`. A file that does not exist gives no warning.
void warnIfOthersHaveAccess(String path, String what) {
  // Windows has no such permissions.
  if (Platform.isWindows) return;
  final stat = FileStat.statSync(path);
  if (stat.type != FileSystemEntityType.file || stat.mode & 0x3F == 0) return;
  if (!_warned.add(path)) return;

  var command = 'chmod 600 on that file';
  if (keyFileWarningNamesPath) {
    try {
      command = 'chmod 600 ${shellQuote(path)}';
    } on UnsafeValueException {
      // A control character in the path: the warning does not show it.
    }
  }
  keyFileWarningSink('WARNING: Other users of this computer have access to '
      'the $what. Run: $command');
}
