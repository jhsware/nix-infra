// The variables and the arguments of `action` (lib/action_script.dart). How
// they reach a script on a node: ssh_exit_status_test.dart.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:nix_infra/action_script.dart';
import 'package:nix_infra/ssh.dart';
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

const _secret = 's3cret-value';

/// An [Exception] whose text does not hold [_secret].
Matcher _throwsWithoutSecret(Object text) =>
    throwsA(isA<Exception>().having(
        (e) => '$e', 'text', allOf(text, isNot(contains(_secret)))));

void main() {
  group('parseActionVariables', () {
    test('the value is everything after the first "="', () {
      expect(parseActionVariables(['A=b=c==', '_a1=', 'URL=x?a=1&b=2']), [
        (name: 'A', value: 'b=c=='),
        (name: '_a1', value: ''),
        (name: 'URL', value: 'x?a=1&b=2'),
      ]);
    });

    test('blanks in a value are kept, before a name they are not', () {
      expect(parseActionVariables('A= 1 , B=2'.split(',')),
          [(name: 'A', value: ' 1 '), (name: 'B', value: '2')]);
    });

    test('empty entries are ignored', () {
      expect(parseActionVariables(''.split(',')), isEmpty);
      expect(parseActionVariables('A=1,, '.split(',')),
          [(name: 'A', value: '1')]);
    });

    for (final entry in [
      _secret,
      '=$_secret',
      '1A=$_secret',
      'A B=$_secret',
      'A;id=$_secret',
      'A =$_secret',
      'Ä=$_secret',
    ]) {
      test('refuses the entry $entry without showing it', () {
        expect(() => parseActionVariables(['OK=1', entry]),
            _throwsWithoutSecret(contains('Entry 2 of --env-vars')));
      });
    }

    test('refuses a line break in a value without showing it', () {
      expect(() => parseActionVariables(['TOKEN=$_secret\nB=1']),
          _throwsWithoutSecret(contains('the variable TOKEN')));
    });
  });

  group('splitShellWords', () {
    const cases = {
      '': <String>[],
      '  \n ': <String>[],
      'create-user --name=x': ['create-user', '--name=x'],
      ' a \t b\nc ': ['a', 'b', 'c'],
      "a'b c'd": ['ab cd'],
      '"a b" \'c d\'': ['a b', 'c d'],
      "'' \"\"": ['', ''],
      r'a\ b \\ \"': ['a b', r'\', '"'],
      r'''"a\"b\\c\d\$e"''': [r'a"b\c\d$e'],
      r"'a\b'": [r'a\b'],
      'a\\\nb': ['ab'],
    };
    cases.forEach((text, words) {
      test('splits ${text.replaceAll('\n', r'\n')}', () async {
        expect(splitShellWords(text), words);
        // The same as a shell, where a line break ends the command.
        if (!text.contains('\n') || text.contains('\\\n')) {
          final shell = await Process.run('/bin/sh', [
            '-c',
            r'''eval "set -- $1"; for w in "$@"; do printf '%s\0' "$w"; done''',
            'sh',
            text,
          ]);
          expect((shell.stdout as String).split('\x00')..removeLast(), words);
        }
      });
    });

    test('a backslash at the end is plain text', () {
      expect(splitShellWords(r'a b\'), ['a', r'b\']);
    });

    test('expands nothing', () {
      expect(splitShellWords(r'$A `id` $(id) a;id * ~ a|b >f #c'), [
        r'$A', '`id`', r'$(id)', 'a;id', '*', '~', 'a|b', '>f', '#c', //
      ]);
    });

    test('refuses a quote that is not closed without showing the text', () {
      expect(() => splitShellWords("a '$_secret"),
          _throwsWithoutSecret(contains('not closed')));
      expect(() => splitShellWords('a "$_secret'),
          _throwsWithoutSecret(contains('not closed')));
    });
  });

  test('actionEnvFile quotes each value', () {
    expect(
        actionEnvFile([(name: 'A', value: "it's \$x"), (name: 'B', value: '')]),
        "export A='it'\\''s \$x'\nexport B=''\n");
  });

  test('runActionScriptOverSsh checks its input before it connects', () {
    // An address that cannot be reached: a connection would time out.
    final node = ClusterNode('n', '192.0.2.1', 1, 'test-key');
    Future<void> action(
            {String appModule = 'app',
            String cmd = 'x',
            String envVar = 'A=1'}) =>
        runActionScriptOverSsh(Directory.systemTemp, [node],
            target: node, appModule: appModule, cmd: cmd, envVars: [envVar]);

    expect(action(appModule: '../app'),
        _throwsWithoutSecret(contains('app module')));
    expect(action(cmd: "'$_secret"), _throwsWithoutSecret(contains('quote')));
    expect(action(cmd: '"$_secret\n"'),
        _throwsWithoutSecret(contains('an argument of the action')));
    expect(action(envVar: _secret), _throwsWithoutSecret(contains('Entry 1')));
  });
}
