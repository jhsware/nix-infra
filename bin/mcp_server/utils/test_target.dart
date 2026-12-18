// The rule for the `target` of the dev MCP tools that start
// `__test__/run-tests.sh` (`test-runner`, `test-environment`). The value
// reaches the script only as the environment variable `TARGET`, never the
// command, so only node-name characters are allowed.

/// The `target` values the tools accept: node names.
final testTargetPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$');

/// The answer of the tools to a `target` that is not a node name.
const invalidTestTargetText =
    'Invalid target: use letters, digits, "-" and "_" (at most 63 characters)';

/// Checks [arg]: null or '' is no target, anything not a node name an error.
({String? target, String? error}) parseTestTarget(Object? arg) {
  if (arg == null || arg == '') return (target: null, error: null);
  if (arg is String && testTargetPattern.hasMatch(arg)) {
    return (target: arg, error: null);
  }
  return (target: null, error: invalidTestTargetText);
}

/// [scriptEnvironment] plus `TARGET`; unchanged when [target] is null.
Map<String, String> withTestTarget(
        Map<String, String> scriptEnvironment, String? target) =>
    target == null
        ? scriptEnvironment
        : {...scriptEnvironment, 'TARGET': target};
