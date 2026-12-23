// Helpers that turn a value into a safe part of a shell command, a Nix file
// or an OpenSSL config, or check that it has the form of an address, a host
// or a file name.
//
// Escape a value where the string is built, not where the value is read:
// only that place knows the context. A value that is escaped twice, or for
// another context, is wrong. A check (`check...`) belongs where the value is
// read, or right before its use; it returns the value.
//
// Which helper to use:
// - A value in a shell command, local or remote: `shellQuote`, or
//   `shellCommand` for a whole argument list. The result is a complete word:
//   never put it between quotes. When the command text is itself an argument
//   of a shell (`ssh host <command>`, `sh -c <command>`), quote that text
//   once more as a whole. A local program that is started with an argument
//   list, without a shell, needs no quoting (`runLocal` in
//   lib/local_process.dart, `runSsh` in lib/ssh_identity.dart).
// - A value that is an argument of its own and may start with `-`:
//   `checkOperand` as well, unless the program supports `--` and the call
//   uses it. A quoted `'-x'` is still an option. A value after a fixed
//   prefix (`/root/secrets/<name>`) does not need it.
// - A value that is one name in a path: `checkPathSegment`.
// - An address from outside (etcd, servers.yaml, an API): `checkIpAddress`,
//   or `checkHost` where a host name is allowed too.
// - A value in Nix code that nix-infra builds: `nixStringLiteral`. A value
//   for a placeholder in a `.nix` file needs none of these: `substitute`
//   (lib/helpers.dart) escapes it.
// - A field of a certificate: `opensslSubjectValue` in the text of `-subj`,
//   `opensslConfigValue` in an OpenSSL config file.
//
// Every helper refuses control characters. Pass `secret: true` for a value
// that may be a secret: then the error does not show it.
import 'dart:convert';
import 'dart:io';

/// The longest value, JSON-encoded, that [quoteForMessage] shows.
const _maxShownLength = 80;

final _controlChar = RegExp(r'[\x00-\x1F\x7F]');

/// Thrown when a value cannot be used safely where it is needed.
class UnsafeValueException implements Exception {
  /// Leave out [value] when it may be a secret.
  const UnsafeValueException(this.what, this.reason, {this.value});

  /// The kind of value, such as `node name`.
  final String what;

  /// Why it is refused, such as `it contains a control character`.
  final String reason;

  final String? value;

  @override
  String toString() {
    final shown = value == null ? '' : ' ${quoteForMessage(value!)}';
    return 'Unsafe value for $what$shown: $reason';
  }
}

/// [value] JSON-encoded for a message, so that it cannot send control
/// characters to the terminal, and cut at 80 characters. Use it for text from
/// outside, such as an entry in etcd.
String quoteForMessage(String value) {
  final encoded = jsonEncode(value).replaceAllMapped(
    RegExp(r'[\x7F-\x9F]'),
    (m) => '\\u${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
  );
  return encoded.length <= _maxShownLength
      ? encoded
      : '${encoded.substring(0, _maxShownLength)}...';
}

/// Returns [value], or throws an [UnsafeValueException] when it holds a
/// control character (0x00-0x1F or 0x7F). [what] names the kind of value.
String checkNoControlChars(String value, String what, {bool secret = false}) {
  if (_controlChar.hasMatch(value)) {
    throw UnsafeValueException(
      what,
      'it contains a control character',
      value: secret ? null : value,
    );
  }
  return value;
}

/// [value] as exactly one word of a POSIX shell. It is always quoted; an
/// empty value gives `''`.
String shellQuote(
  String value, {
  String what = 'shell argument',
  bool secret = false,
}) {
  checkNoControlChars(value, what, secret: secret);
  return "'${value.replaceAll("'", r"'\''")}'";
}

/// The shell command with the words [args], each of them quoted.
String shellCommand(List<String> args) => args.map(shellQuote).join(' ');

/// The shell script [script] as one word, for `sh -c <word>`.
///
/// Unlike [shellQuote] it accepts line breaks and tabs, which a script may
/// have. Only for a text that is a script already: every value in it must
/// have been quoted when the script was built.
String shellQuoteScript(String script) {
  if (script.contains('\x00')) {
    throw const UnsafeValueException(
        'shell script', 'it contains a null character');
  }
  return "'${script.replaceAll("'", r"'\''")}'";
}

/// Returns [value], or throws when a program could read it as an option:
/// when it starts with `-`.
String checkOperand(String value, String what) {
  checkNoControlChars(value, what);
  if (value.startsWith('-')) {
    throw UnsafeValueException(what, 'it starts with "-"', value: value);
  }
  return value;
}

final _ipAddressChars = RegExp(r'^[0-9A-Fa-f:.]+$');

/// The IPv4 or IPv6 address [value], or null. An address with a scope id
/// (`fe80::1%eth0`) or with blanks around it is not accepted.
String? _tryIpAddress(String value) => _ipAddressChars.hasMatch(value)
    ? InternetAddress.tryParse(value)?.address
    : null;

/// Returns the IPv4 or IPv6 address [value], or throws when it is not one.
/// A scope id (`%eth0`) and blanks around the address are refused.
String checkIpAddress(String value, String what) {
  checkNoControlChars(value, what);
  return _tryIpAddress(value) ??
      (throw UnsafeValueException(
        what,
        'it is not an IP address',
        value: value,
      ));
}

/// One label of a host name (RFC 1123): letters, digits and `-`, not first
/// or last a `-`, at most 63 characters.
final _hostLabel = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$');

/// Returns [value], or throws when it is neither an IP address nor a host
/// name as in RFC 1123.
///
/// The last label of a host name is not a number, so that a wrong address
/// such as `10.0.0.256` is not taken for a host name.
String checkHost(String value, String what) {
  checkNoControlChars(value, what);
  final address = _tryIpAddress(value);
  if (address != null) return address;
  final labels = value.split('.');
  if (value.length > 253 ||
      !labels.every(_hostLabel.hasMatch) ||
      RegExp(r'^[0-9]+$').hasMatch(labels.last)) {
    throw UnsafeValueException(
      what,
      'it is not an IP address or a host name',
      value: value,
    );
  }
  return value;
}

/// Returns [value], or throws when it is not one name in a path: when it is
/// empty, `.` or `..`, or contains `/`.
String checkPathSegment(String value, String what) {
  checkNoControlChars(value, what);
  if (value.isEmpty || value == '.' || value == '..' || value.contains('/')) {
    throw UnsafeValueException(
      what,
      'it must not be empty, "." or "..", or contain "/"',
      value: value,
    );
  }
  return value;
}

/// The characters that have a meaning in a Nix `"..."` string. Every `$` is
/// one of them: the text after the value may start with `{`.
final _nixStringSpecial = RegExp(r'[\\"$]');

/// [value] as the content of a Nix `"..."` string, without the quotes.
String escapeNixString(
  String value, {
  String what = 'Nix string',
  bool secret = false,
}) {
  checkNoControlChars(value, what, secret: secret);
  return value.replaceAllMapped(_nixStringSpecial, (m) => '\\${m[0]}');
}

/// [value] as a complete Nix `"..."` string.
String nixStringLiteral(
  String value, {
  String what = 'Nix string',
  bool secret = false,
}) => '"${escapeNixString(value, what: what, secret: secret)}"';

/// [value] as one value in the text of `openssl req -subj`, such as
/// `/C=SE/O=<value>/CN=<value>`: there `/` and `+` start the next field, and
/// `\` escapes a character.
String opensslSubjectValue(String value, {String what = 'subject field'}) {
  checkNoControlChars(value, what);
  return value.replaceAllMapped(RegExp(r'[\\/+=]'), (m) => '\\${m[0]}');
}

/// [value] as a value, or a part of one, in an OpenSSL config file, after
/// `<name> = `. There `$` starts a variable, `#` a comment, a quote a quoted
/// text, and `\` escapes a character.
///
/// Blanks at the start and the end of a line are dropped by OpenSSL.
String opensslConfigValue(
  String value, {
  String what = 'OpenSSL config value',
}) {
  checkNoControlChars(value, what);
  return value.replaceAllMapped(
    RegExp(r'''[\\$#"'`]'''),
    (m) => '\\${m[0]}',
  );
}
