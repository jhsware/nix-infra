// The scripts that run as root on a machine while NixOS is installed: which
// version of them, and the shell text that downloads and checks them.
//
// Each release of nix-infra pins one commit of nixos-infect and one version
// of the Nix installer, with their SHA-256. A push to nixos-infect changes
// nothing until a release moves the pin (RELEASING.md).
import 'package:nix_infra/escape.dart';

/// The commit of https://github.com/jhsware/nixos-infect that is used when
/// the caller names no other. Change it together with [pinnedInfectSha256].
const pinnedInfectCommit = '957d385079f383f5a84d7d62673e5b8341d44867';

/// The SHA-256 of the file `nixos-infect` at [pinnedInfectCommit].
const pinnedInfectSha256 =
    'f8473855f3d43f7f2244d140deaf93f51d1dc1fc1f3cb08c1f2c5bba40d91425';

/// The version of Nix that nixos-infect installs to build the first system.
/// Change it together with [pinnedNixInstallerSha256].
const pinnedNixInstallerVersion = '2.36.1';

/// The SHA-256 of [nixInstallerUrl] for [pinnedNixInstallerVersion]. That
/// script checks the SHA-256 of the archive that it downloads itself.
const pinnedNixInstallerSha256 =
    '70747cfedea7aa9306e0aed7344736d95602c7c85578a2d4b5f23e9a3f1bcd36';

/// The install script of Nix [version].
String nixInstallerUrl(String version) =>
    'https://releases.nixos.org/nix/nix-$version/install';

/// The script `nixos-infect` at [commit], or the script [mutation] of its
/// folder `mutations`.
String infectScriptUrl(String commit, {String? mutation}) {
  final file = mutation == null
      ? 'nixos-infect'
      : 'mutations/${Uri.encodeComponent(mutation)}';
  return 'https://raw.githubusercontent.com/jhsware/nixos-infect/$commit/$file';
}

final _commitForm = RegExp(r'^[0-9a-f]{40}$');
final _sha256Form = RegExp(r'^[0-9a-f]{64}$');

/// One version of the script that installs NixOS, and its SHA-256.
class InfectSource {
  const InfectSource._(this.commit, this.sha256, this.mutation);

  /// Throws an [UnsafeValueException] when a value does not have its form.
  factory InfectSource({
    required String commit,
    required String sha256,
    String? mutation,
  }) {
    if (!_commitForm.hasMatch(commit)) {
      throw UnsafeValueException(
        '--infect-commit',
        'expected the full commit hash, 40 characters 0-9 and a-f',
        value: commit,
      );
    }
    if (!_sha256Form.hasMatch(sha256)) {
      throw UnsafeValueException(
        '--infect-sha256',
        'expected 64 characters 0-9 and a-f',
        value: sha256,
      );
    }
    if (mutation != null) checkPathSegment(mutation, '--mutation');
    return InfectSource._(commit, sha256, mutation);
  }

  /// The source for the options of `provision`: [pinned] when none is given.
  ///
  /// Throws a [FormatException] with a text for the user when a value does
  /// not have its form or an option that belongs to it is missing.
  factory InfectSource.fromOptions({
    String? commit,
    String? sha256,
    String? mutation,
  }) {
    try {
      if (mutation != null) checkPathSegment(mutation, '--mutation');
      if (commit != null && sha256 != null) {
        return InfectSource(commit: commit, sha256: sha256, mutation: mutation);
      }
    } on UnsafeValueException catch (e) {
      throw FormatException(e.toString());
    }

    final howTo = 'Read the script at the commit you want to use, and get its '
        'SHA-256 with:\n'
        "  curl -fsSL '${infectScriptUrl('<commit>', mutation: mutation)}' "
        '| shasum -a 256';
    if (commit != null) {
      throw FormatException('--infect-commit needs --infect-sha256. $howTo');
    }
    if (sha256 != null) {
      throw FormatException('--infect-sha256 needs --infect-commit. $howTo');
    }
    if (mutation != null) {
      throw FormatException(
          '--mutation needs --infect-commit and --infect-sha256: mutations '
          'are not part of the version that nix-infra pins. $howTo');
    }
    return pinned;
  }

  /// The version that this release of nix-infra was made with.
  static const pinned =
      InfectSource._(pinnedInfectCommit, pinnedInfectSha256, null);

  /// The full hash of a commit of https://github.com/jhsware/nixos-infect.
  final String commit;

  /// The SHA-256 of the file at [url].
  final String sha256;

  /// The name of a script in the folder `mutations`, or null for
  /// `nixos-infect` itself.
  final String? mutation;

  String get url => infectScriptUrl(commit, mutation: mutation);

  bool get isPinned =>
      commit == pinned.commit && sha256 == pinned.sha256 && mutation == null;

  /// Which version it is, for the user.
  @override
  String toString() => isPinned
      ? 'nixos-infect $commit (pinned by this release of nix-infra)'
      : '${mutation == null ? 'nixos-infect' : 'the mutation $mutation'} '
          '$commit (NOT the pinned version: given with --infect-commit)';
}

/// How the reason of `fetch_checked` starts when a file was downloaded but is
/// not the expected one.
const _wrongHash = 'wrong SHA-256 of';

/// Whether [output] of the install script says that a downloaded file was not
/// the expected one. A new attempt downloads the same file.
bool hasWrongHash(String output) =>
    RegExp('^NIX_INFRA_FAIL .*: $_wrongHash ', multiLine: true)
        .hasMatch(output);

/// Thrown when a script that was downloaded on a node is not the expected
/// one. It did not run.
class InfectHashException implements Exception {
  const InfectHashException(this.nodeNames);

  final List<String> nodeNames;

  @override
  String toString() =>
      'A downloaded install script does not have the expected SHA-256 on: '
      '${nodeNames.join(', ')} (see NIX_INFRA_FAIL above). It did not run, '
      'and these nodes were not changed. With --infect-commit, check that '
      '--infect-sha256 belongs to the same file. Otherwise the file is not '
      'the one that nix-infra was released with: do not work around it.';
}

/// The shell function `fetch_checked <name> <url> <sha256> <file>`, for any
/// POSIX shell. It downloads the url to the file and compares the SHA-256.
/// When something fails it prints the reason on one line of stdout and
/// returns 1.
///
/// [protocols] is the value of `curl --proto`, which also holds for
/// redirects. Only tests use another one.
String fetchCheckedFunction({String protocols = '=https'}) => '''
fetch_checked() {
  # The file must exist: some versions of curl make none for an empty answer.
  true >"\$4" || { echo "could not write \$4"; return 1; }
  fetch_error=\$(curl -fsSL --proto ${shellQuote(protocols)} --max-time 60 -o "\$4" "\$2" 2>&1) || {
    printf 'could not download %s from %s: %s\\n' "\$1" "\$2" "\$fetch_error" | tr '\\n' ' '
    return 1
  }
  actual_hash=\$(sha256sum <"\$4") || { echo "could not compute the SHA-256 of \$1"; return 1; }
  actual_hash=\${actual_hash%% *}
  [ "\$actual_hash" = "\$3" ] || {
    printf '$_wrongHash %s (%s): expected %s, got %s\\n' "\$1" "\$2" "\$3" "\$actual_hash"
    return 1
  }
}
''';
