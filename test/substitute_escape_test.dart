// How substitute() (lib/helpers.dart) places values in a `.nix` file. When
// `nix-instantiate` is on PATH, Nix itself reads the results.
import 'dart:convert';
import 'dart:io';

import 'package:nix_infra/cluster_node.dart';
import 'package:nix_infra/control_node.dart';
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

import 'support/ssh_test_env.dart';

/// [template] as Nix source with [value] for `[%%x%%]`.
String render(String template, String value) =>
    substitute(template, {'x': value}, isNix: true, source: 'nodes/a.nix');

Matcher throwsUnsafe(String text) => throwsA(
  isA<UnsafeValueException>().having((e) => '$e', 'text', contains(text)),
);

/// The values that the expressions [sources] have in Nix.
List<Object?> evalAll(List<String> sources) {
  final dir = Directory.systemTemp.createTempSync('nix_infra_escape_');
  try {
    // A file for each: a source that is not closed cannot reach the next.
    for (final (i, source) in sources.indexed) {
      File('${dir.path}/$i.nix').writeAsStringSync(source);
    }
    final all = File('${dir.path}/all.nix')
      ..writeAsStringSync(
        '[\n'
        '${[for (var i = 0; i < sources.length; i++) '(import ./$i.nix)\n'].join()}]',
      );
    final result = Process.runSync(
      'nix-instantiate',
      ['--eval', '--strict', '--json', all.path],
      environment: {
        'NIX_STATE_DIR': '${dir.path}/state',
        'NIX_STORE_DIR': '${dir.path}/store',
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      fail('nix-instantiate failed:\n${result.stderr}');
    }
    return jsonDecode(result.stdout as String) as List;
  } finally {
    dir.deleteSync(recursive: true);
  }
}

final nixSkip = findSshTool('nix-instantiate') == null
    ? 'nix-instantiate not on PATH'
    : false;

void main() {
  group('in a "..." string', () {
    test(r'\, " and $ are escaped', () {
      expect(render('"[%%x%%]"', 'a"b'), r'"a\"b"');
      expect(render('"[%%x%%]"', r'a${b}'), r'"a\${b}"');
      expect(render('"[%%x%%]"', r'a\b'), r'"a\\b"');
      expect(render('"[%%x%%]"', "a''b"), "\"a''b\"");
    });

    test(r'the $ of an interpolation cannot be split over the edge', () {
      expect(render('"[%%x%%]{b}"', r'a$'), r'"a\${b}"');
      expect(render(r'"$[%%x%%]"', '{b}'), r'"$\{b}"');
      expect(render(r'"$$[%%x%%]"', '{b}'), r'"$${b}"');
    });
  });

  group("in a ''...'' string", () {
    test(r"' and $ are escaped", () {
      expect(render("''[%%x%%]''", "a''b"), r"''a''\'''\'b''");
      expect(render("''[%%x%%]''", r'a${b}'), r"''a''${b}''");
      expect(
        render("''[%%x%%]''", r'a"b\c'),
        r"''a"
        r'"b\c'
        r"''",
      );
    });

    test('nothing can be split over the edge', () {
      expect(render("''[%%x%%]{b}''", r'a$'), r"''a''${b}''");
      expect(render("''[%%x%%]''", "a'"), r"''a''\'''");
      expect(render(r"''$[%%x%%]''", '{b}'), r"''$''\{b}''");
    });

    test('a value between quotes, as in a shell script', () {
      expect(render("''echo '[%%x%%]' ''", 'web-1'), "''echo 'web-1' ''");
      expect(render("''echo '[%%x%%]' ''", "a'b"), r"''echo 'a''\'b' ''");
      expect(
        render("''echo '[%%x%%]' ''", r'${b}'),
        r"''echo '${"
        r'"\${b}"'
        r"}' ''",
      );
      expect(render("''echo '[%%x%%]' ''", ''), "''echo '\${\"\"}' ''");
    });
  });

  group('in code', () {
    test('a plain value is inserted as it is', () {
      expect(
        render('[ ./nodes/[%%x%%].nix ]', 'web-1'),
        '[ ./nodes/web-1.nix ]',
      );
      expect(
        render(r'"${ toString [%%x%%] }"', '25.11'),
        r'"${ toString 25.11 }"',
      );
    });

    test('another value stops, naming the placeholder and the file', () {
      for (final value in [
        '',
        'a b',
        'a;b',
        '"a"',
        "''a''",
        r'${a}',
        '{}',
        '(a)',
        'a#b',
        'a/*b',
        'åäö',
        '..',
        '../a',
        'a/../b',
        'a/..',
      ]) {
        for (final template in ['./[%%x%%].nix', r'"${ [%%x%%] }"']) {
          expect(
            () => render(template, value),
            throwsUnsafe('[%%x%%] in nodes/a.nix'),
            reason: value,
          );
        }
      }
      expect(render('./[%%x%%].nix', 'a..b'), './a..b.nix');
    });
  });

  test('a control character is refused in every string and in code', () {
    for (final template in ['"[%%x%%]"', "''[%%x%%]''", '[%%x%%]']) {
      for (final value in ['a\nb', 'a\u0000', '\u007f']) {
        expect(
          () => render(template, value),
          throwsUnsafe('[%%x%%] in nodes/a.nix'),
        );
      }
    }
  });

  test('a value cannot follow a backslash or a \$ that would change it', () {
    expect(render(r'"\[%%x%%]"', 'web-1'), r'"\web-1"');
    expect(() => render(r'"\[%%x%%]"', '" + b'), throwsUnsafe('backslash'));
    expect(() => render(r'"\[%%x%%]"', ''), throwsUnsafe('backslash'));
    expect(() => render(r"''''\[%%x%%]''", "'"), throwsUnsafe('backslash'));
    expect(() => render(r'"$[%%x%%]{b}"', ''), throwsUnsafe('empty'));
    expect(render(r'"$[%%x%%] b"', ''), r'"$ b"');
  });

  test('a comment is left as it is, with any value', () {
    const source = '# [%%x%%]\n/* [%%x%%] */ 1';
    expect(render(source, 'a\n"b'), source);
  });

  test('a quote in a key does not change the context of the next value', () {
    expect(
      substitute('[ "[%%we"b.ipv4%%]" "[%%x%%]" ]', {
        'we"b.ipv4': '10.0.0.1',
        'x': 'a b"',
      }, isNix: true),
      r'[ "10.0.0.1" "a b\"" ]',
    );
  });

  test('text that is not Nix gets the value unchanged', () {
    const value = 'a"b\'\'\${c}\\\n';
    expect(substitute('"[%%x%%]"', {'x': value}), '"$value"');
  });

  group('nixExpressions', () {
    final nodes = [
      ClusterNode('etcd001', '203.0.113.1', 1, 'key'),
      ClusterNode('etcd002', '203.0.113.2', 2, 'key'),
    ];

    test('are inserted as they are, in code only', () {
      String render(String template) => substitute(
        template,
        {},
        nixExpressions: {'x': '[ "a" ]'},
        isNix: true,
        source: 'a.nix',
      );
      expect(render('a = [%%x%%];'), 'a = [ "a" ];');
      expect(render(r'"${ f [%%x%%] }"'), r'"${ f [ "a" ] }"');
      expect(render('a = 1; # [%%x%%]'), 'a = 1; # [%%x%%]');
      for (final template in ['"[%%x%%]"', "''[%%x%%]''"]) {
        expect(() => render(template), throwsUnsafe('[%%x%%] in a.nix'));
      }
    });

    test('etcdClusterExpression', () {
      expect(
        etcdClusterExpression(nodes),
        '{ name = "etcd001"; ip = "203.0.113.1"; } '
        '{ name = "etcd002"; ip = "203.0.113.2"; }',
      );
      expect(
        etcdClusterExpression([ClusterNode(r'a"${b}', '::1', 1, 'key')]),
        r'{ name = "a\"\${b}"; ip = "::1"; }',
      );
      expect(
        () => etcdClusterExpression([ClusterNode('a\n', '::1', 1, 'key')]),
        throwsUnsafe('node name'),
      );
    });

    test('trustedKeysExpression', () {
      expect(trustedKeysExpression([]), '[  ]');
      expect(
        trustedKeysExpression(['a-1:Zm9v+/=', 'b-1:YmFy']),
        '[ "a-1:Zm9v+/=" "b-1:YmFy" ]',
      );
      expect(trustedKeysExpression([r'a"${b}']), r'[ "a\"\${b}" ]');
      // The key comes from a secret file.
      expect(
        () => trustedKeysExpression(['hunter2\n']),
        throwsA(
          isA<UnsafeValueException>().having(
            (e) => '$e',
            'text',
            isNot(contains('hunter2')),
          ),
        ),
      );
    });
  });

  test('ordinary values: the same text as before, byte for byte', () {
    const template = r'''
{ config, pkgs, lib, ... }:
let nixVersion = "[%%nixVersion%%]"; # [%%nixVersion%%]
in {
  imports = [ ./hardware-configuration.nix ./[%%nodeName%%].nix ];
  networking.hostName = "[%%nodeName%%]";
  users.users.root.openssh.authorizedKeys.keys = [
    "[%%sshKey%%]"
  ];
  services.etcd-cluster.nodes = [ [%%etcdCluster%%] ];
  nix.settings.trusted-public-keys = [%%nix-store.trusted-public-keys%%];
  system.activationScripts.ip = ''
    # address of ${config.networking.hostName}
    echo '[%%localhost.ipv4%%]' "$HOME" ''${HOME} [%%localhost.ipv4%%]
  '';
  system.stateVersion = "[%%stateVersion%%]";
}
''';
    const values = {
      'nixVersion': '25.11',
      'nodeName': 'web-1',
      'sshKey': 'ssh-ed25519 AAAAC3Nza+/= user@host (work)',
      'localhost.ipv4': '203.0.113.7',
      'stateVersion': '24.11',
    };
    // As the callers built them before the escaping.
    const expressions = {
      'etcdCluster': '{ name = "etcd001"; ip = "203.0.113.1"; }',
      'nix-store.trusted-public-keys': '[ "a-1:Zm9v+/=" ]',
    };
    var expected = template;
    for (final MapEntry(:key, :value) in {...values, ...expressions}.entries) {
      expected = expected.replaceAll('[%%$key%%]', value);
    }
    expected = expected.replaceFirst('# 25.11', '# [%%nixVersion%%]');

    expect(
      substitute(
        template,
        values,
        nixExpressions: {
          'etcdCluster': etcdClusterExpression([
            ClusterNode('etcd001', '203.0.113.1', 1, 'key'),
          ]),
          'nix-store.trusted-public-keys': trustedKeysExpression([
            'a-1:Zm9v+/=',
          ]),
        },
        isNix: true,
      ),
      expected,
    );
  });

  test('Nix reads exactly the value in every string', () {
    const values = [
      'web-1',
      '',
      'a"b',
      r'a${b}',
      r'${b}',
      r'{b}',
      "a''b",
      "''",
      "'",
      "'a'",
      r"'${b}'",
      r"$'",
      r"'$",
      r'$',
      r'$$',
      r'$${b}',
      r'a$',
      r'\',
      r'\"',
      r'\${b}',
      r'\n',
      r"''\n",
      r"''$",
      r"'';}{#/*",
      'åäö 日本 😀',
    ];
    // The text around the value, as it is in the source and as Nix reads it.
    const quoted = [
      (r'"', r'"', '', ''),
      (r'"a ', r'{b}"', 'a ', '{b}'),
      (r'"$', r' "', r'$', ' '),
      (r'"$$', r'{b}"', r'$$', '{b}'),
      (r'"\$', r'{b}"', r'$', '{b}'),
      (r'"${"c"}', r'${"d"}"', 'c', 'd'),
    ];
    const indented = [
      (r"''", r"''", '', ''),
      (r"''a ", r"{b}''", 'a ', '{b}'),
      (r"''a '", r"' b''", "a '", "' b"),
      (r"''a '''", r"''' b''", "a ''", "'' b"),
      (r"''a $", r" b''", r'a $', ' b'),
      (r"''a ''$", r"{b}''", r'a $', '{b}'),
      (r"''a ''\'", r"''\' b''", "a '", "' b"),
      (r"''a ${''c''}", r"${''d''}''", 'a c', 'd'),
    ];
    final sources = <String>[];
    final expected = <String>[];
    for (final (before, after, readBefore, readAfter) in [
      ...quoted,
      ...indented,
    ]) {
      for (final value in values) {
        sources.add(render('$before[%%x%%]$after', value));
        expected.add('$readBefore$value$readAfter');
      }
    }
    final results = evalAll(sources);
    for (final (i, result) in results.indexed) {
      expect(result, expected[i], reason: sources[i]);
    }
  }, skip: nixSkip);

  test('Nix reads a literal of nixStringLiteral as the value', () {
    const values = [r'a"b\c${d}$', "''", r'$${a}', r'\n', 'åäö'];
    expect(evalAll([for (final v in values) nixStringLiteral(v)]), values);
  }, skip: nixSkip);
}
