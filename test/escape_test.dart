// The helpers of lib/escape.dart. The shell helpers are tested with a real
// /bin/sh.
@TestOn('mac-os || linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/escape.dart';
import 'package:test/test.dart';

Matcher throwsUnsafe([Object? text]) => throwsA(
  isA<UnsafeValueException>().having(
    (e) => '$e',
    'text',
    text ?? startsWith('Unsafe value for '),
  ),
);

/// What [command] prints in /bin/sh.
String sh(String command) {
  final result = Process.runSync(
    '/bin/sh',
    ['-c', command],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  expect(result.exitCode, 0, reason: '$command\n${result.stderr}');
  expect(result.stderr, isEmpty, reason: command);
  return result.stdout as String;
}

const shellValues = [
  '',
  'web-1',
  ' two  words ',
  "it's",
  "'",
  "''",
  "'; id; '",
  '"quoted"',
  r'back\slash\',
  r'$(id)',
  r'$HOME ${HOME}',
  '`id`',
  'a;id',
  'a|id',
  'a&id',
  'a>b<c',
  '*',
  '~',
  '-n',
  '--version',
  '#a !b [c] {d,e} (f)',
  'åäö 日本 😀',
];

void main() {
  group('shellQuote', () {
    test('gives the value back from a real shell', () {
      for (final value in shellValues) {
        expect(sh('printf %s ${shellQuote(value)}'), value);
      }
    });

    test('gives exactly one word', () {
      for (final value in shellValues) {
        expect(
          sh('set -- ${shellQuote(value)}; echo \$#'),
          '1\n',
          reason: value,
        );
      }
    });

    test('always quotes', () {
      expect(shellQuote(''), "''");
      expect(shellQuote('web-1'), "'web-1'");
      expect(shellQuote("a'b"), r"'a'\''b'");
    });

    test('a quoted command survives a second shell', () {
      for (final value in shellValues) {
        final command = shellCommand(['printf', '%s', value]);
        expect(sh('/bin/sh -c ${shellQuote(command)}'), value);
      }
    });
  });

  test('shellCommand quotes every word', () {
    expect(shellCommand(['ls', '-l', 'a b']), "'ls' '-l' 'a b'");
    expect(
      sh(shellCommand(['printf', r'%s\n', ...shellValues])),
      shellValues.map((v) => '$v\n').join(),
    );
  });

  test('shellQuoteScript keeps a script with line breaks as it is', () {
    for (final value in shellValues) {
      final script = 'A=${shellQuote(value)}\n\tprintf %s "\$A"\n';
      expect(sh('/bin/sh -c ${shellQuoteScript(script)}'), value);
    }
    expect(() => shellQuoteScript('echo a\x00b'),
        throwsUnsafe(contains('null character')));
  });

  test('every helper refuses control characters', () {
    final helpers = <String, void Function(String)>{
      'checkNoControlChars': (v) => checkNoControlChars(v, 'node name'),
      'shellQuote': (v) => shellQuote(v, what: 'node name'),
      'shellCommand': (v) => shellCommand(['ls', v]),
      'checkOperand': (v) => checkOperand(v, 'node name'),
      'checkIpAddress': (v) => checkIpAddress(v, 'node name'),
      'checkHost': (v) => checkHost(v, 'node name'),
      'checkPathSegment': (v) => checkPathSegment(v, 'node name'),
      'escapeNixString': (v) => escapeNixString(v, what: 'node name'),
      'nixStringLiteral': (v) => nixStringLiteral(v, what: 'node name'),
      'opensslSubjectValue': (v) => opensslSubjectValue(v, what: 'node name'),
      'opensslConfigValue': (v) => opensslConfigValue(v, what: 'node name'),
    };
    for (final MapEntry(key: name, value: helper) in helpers.entries) {
      for (final code in [for (var c = 0; c < 0x20; c++) c, 0x7F]) {
        for (final value in [
          '10.0.0.1${String.fromCharCode(code)}',
          '${String.fromCharCode(code)}10.0.0.1',
        ]) {
          expect(
            () => helper(value),
            throwsUnsafe(contains('it contains a control character')),
            reason: '$name, character $code',
          );
        }
      }
    }
  });

  group('UnsafeValueException', () {
    String messageOf(void Function() body) {
      try {
        body();
      } on UnsafeValueException catch (e) {
        return '$e';
      }
      return fail('did not throw');
    }

    test('names the kind of value and shows the value JSON-encoded', () {
      expect(
        messageOf(() => checkNoControlChars('a\n"b"\x1B\x7F', 'node name')),
        r'Unsafe value for node name "a\n\"b\"\u001b\u007f": '
        'it contains a control character',
      );
    });

    test('cuts a long value at 80 characters', () {
      expect(
        messageOf(() => checkNoControlChars('${'x' * 200}\n', 'key')),
        'Unsafe value for key "${'x' * 79}...: '
        'it contains a control character',
      );
    });

    test('does not show a secret', () {
      for (final body in [
        () => checkNoControlChars('hunter2\n', 'key', secret: true),
        () => shellQuote('hunter2\n', what: 'key', secret: true),
        () => nixStringLiteral('hunter2\n', what: 'key', secret: true),
      ]) {
        expect(
          messageOf(body),
          'Unsafe value for key: it contains a control character',
        );
      }
    });
  });

  test('checkOperand refuses a leading "-"', () {
    expect(checkOperand('a-b', 'image'), 'a-b');
    expect(
      () => checkOperand('-x', 'image'),
      throwsUnsafe('Unsafe value for image "-x": it starts with "-"'),
    );
    expect(() => checkOperand('--', 'image'), throwsUnsafe());
  });

  test('checkIpAddress', () {
    for (final value in ['10.0.0.1', '203.0.113.7', '::1', '2001:db8::1']) {
      expect(checkIpAddress(value, 'address'), value);
    }
    for (final value in [
      '',
      'fe80::1%eth0',
      '10.0.0.1;id',
      '10.0.0.1 ',
      ' 10.0.0.1',
      '10.0.0.0/24',
      '10.0.0',
      '10.0.0.256',
      'web-1',
      'example.com',
      '-- overlayIp not found in etcd --',
    ]) {
      expect(
        () => checkIpAddress(value, 'address'),
        throwsUnsafe(endsWith('it is not an IP address')),
        reason: value,
      );
    }
  });

  test('checkHost', () {
    for (final value in [
      '10.0.0.1',
      '2001:db8::1',
      'localhost',
      'web-1',
      'Web-1.example.com',
      '1and1.com',
      '${'a' * 63}.se',
    ]) {
      expect(checkHost(value, 'host'), value);
    }
    for (final value in [
      '',
      '-oProxyCommand=id',
      'web-',
      'a..b',
      '.a',
      'a b',
      'a;id',
      'user@host',
      'fe80::1%eth0',
      '10.0.0.256',
      '123',
      '${'a' * 64}.se',
      List.filled(64, 'abc').join('.'),
    ]) {
      expect(() => checkHost(value, 'host'), throwsUnsafe(), reason: value);
    }
  });

  test('checkPathSegment', () {
    for (final value in ['web-1', '.hidden', '...', "it's; id", 'a b', '-x']) {
      expect(checkPathSegment(value, 'file name'), value);
    }
    for (final value in ['', '.', '..', '/', 'a/b', '../a', '/etc']) {
      expect(
        () => checkPathSegment(value, 'file name'),
        throwsUnsafe(),
        reason: value,
      );
    }
  });

  test('nixStringLiteral escapes the special characters', () {
    expect(nixStringLiteral(''), '""');
    expect(nixStringLiteral('web-1'), '"web-1"');
    expect(nixStringLiteral(r'a"b\c'), r'"a\"b\\c"');
    expect(nixStringLiteral(r'${a} $$ $'), r'"\${a} \$\$ \$"');
    expect(nixStringLiteral("''"), "\"''\"");
  });

  test('the OpenSSL helpers leave ordinary values as they are', () {
    for (final value in ['Example AB', 'ops@example.com', '/home/me/ca']) {
      expect(opensslConfigValue(value), value);
    }
    expect(opensslSubjectValue('Example AB, Inc.'), 'Example AB, Inc.');
    expect(opensslSubjectValue(r'A/B = C+D\'), r'A\/B \= C\+D\\');
    expect(opensslConfigValue(r'''\$#"'`'''), r'''\\\$\#\"\'\`''');
  });

  group('with openssl', () {
    late Directory dir;
    setUpAll(() {
      dir = Directory.systemTemp.createTempSync('nix_infra_openssl_');
      runOpenssl(['genrsa', '-out', '${dir.path}/key', '2048']);
    });
    tearDownAll(() => dir.deleteSync(recursive: true));

    /// The company in a certificate request that `openssl req` makes.
    String company(String config, List<String> arguments) {
      File('${dir.path}/conf').writeAsStringSync(config);
      runOpenssl([
        'req', '-new', '-batch', '-config', '${dir.path}/conf', //
        '-key', '${dir.path}/key', '-out', '${dir.path}/csr', ...arguments,
      ]);
      final subject = runOpenssl([
        'req', '-in', '${dir.path}/csr', '-noout', '-subject', //
        '-nameopt', 'sep_multiline,sname,utf8',
      ]).split('\n').where((l) => l.trimLeft().startsWith('O=')).single;
      return subject.trimLeft().substring('O='.length);
    }

    // Printable ASCII in pieces of at most 64 characters, the limit of O.
    final ascii = String.fromCharCodes([for (var c = 0x20; c < 0x7F; c++) c]);
    final values = [
      'x${ascii.substring(0, 48)}x',
      'x${ascii.substring(48)}x',
      r'ends with \',
      r'$HOME ${HOME} $(HOME) $ENV::HOME',
      r'''"a" 'b' `c` #d ;e''',
      r'\n\t\\',
      '/CN=evil+O=evil',
    ];

    test('opensslSubjectValue gives the value back', () {
      for (final value in values) {
        expect(
            company('[ req ]\ndistinguished_name = dn\n[ dn ]\n',
                ['-subj', '/O=${opensslSubjectValue(value)}/CN=x']),
            value);
      }
    });

    test('opensslConfigValue gives the value back', () {
      for (final value in values) {
        expect(
            company(
                '[ req ]\ndistinguished_name = dn\n[ dn ]\n'
                'O = Company\nO_default = ${opensslConfigValue(value)}\n'
                'CN = Name\nCN_default = x\n',
                []),
            value);
      }
    });
  }, skip: hasOpenssl() ? false : 'openssl not found');
}

bool hasOpenssl() {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

String runOpenssl(List<String> arguments) {
  final result = Process.runSync('openssl', arguments,
      stdoutEncoding: utf8, stderrEncoding: utf8);
  expect(result.exitCode, 0, reason: '$arguments\n${result.stderr}');
  return result.stdout as String;
}
