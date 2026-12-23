import 'dart:io';

// The environment of the scripts that the dev MCP server starts
// (`test-runner`, `test-environment`). The caller of the tool reads the output
// of a script, so a script gets the variables of these lists only, and not
// what else the environment of the server holds (docs/SECURITY.md, "Test
// Scripts").

/// What a shell, `ssh` and Nix need.
const _systemNames = {
  'PATH',
  'HOME',
  'USER',
  'LANG',
  'TMPDIR',
  'TERM',
  'SSH_AUTH_SOCK',
};

/// Settings of the CLI, of the scripts of this repository and of the
/// `run-tests.sh` of the templates that are not secret. The tokens and
/// passwords are left out: the CLI reads them from `.env`, and `--pass-env`
/// can add them.
const _settingNames = {
  'CTRL_NODES',
  'ENV',
  'MACHINE_TYPE',
  'NIXOS_VERSION',
  'NO_TEARDOWN',
  'SSH_EMAIL',
  'SSH_KEY',
  'SSH_KEY_MAP_PATH',
  'TEMPLATE_REPO',
  'TEMPLATE_REPO_BRANCH',
  'WORK_DIR',
};

/// `NIX_` includes `NIX_INFRA`, the program that the scripts run.
const _prefixes = ['LC_', 'NIX_', 'CERT_'];

const _passEnvFlag = '--pass-env=';

/// The whole environment of a script: the variables of [parent] that are on
/// the lists of this file, and [added].
Map<String, String> scriptProcessEnvironment(Map<String, String>? added,
        {Map<String, String>? parent}) =>
    {
      for (final MapEntry(:key, :value)
          in (parent ?? Platform.environment).entries)
        if (_systemNames.contains(key) ||
            _settingNames.contains(key) ||
            _prefixes.any(key.startsWith))
          key: value,
      ...?added,
    };

/// The variables of [parent] that `--pass-env=<NAME,...>` in the start
/// [arguments] names. A name that is not set is left out.
///
/// Throws a [FormatException] for a value that is not a list of names.
Map<String, String> passedEnvironment(List<String> arguments,
    {Map<String, String>? parent}) {
  final variables = parent ?? Platform.environment;
  final passed = <String, String>{};
  for (final arg in arguments) {
    if (!arg.startsWith(_passEnvFlag)) continue;
    for (final name in arg.substring(_passEnvFlag.length).split(',')) {
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(name)) {
        // Does not show the value: it may be <name>=<password>.
        throw const FormatException('$_passEnvFlag needs names of environment '
            'variables, separated by commas, without their values');
      }
      if (variables[name] case final value?) passed[name] = value;
    }
  }
  return passed;
}

/// [passedEnvironment], or `ERROR! <text>` on stderr and exit code 2.
Map<String, String> passedEnvironmentOrExit(List<String> arguments) {
  try {
    return passedEnvironment(arguments);
  } on FormatException catch (e) {
    stderr.writeln('ERROR! ${e.message}');
    exit(2);
  }
}
