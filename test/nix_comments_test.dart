import 'package:nix_infra/nix_comments.dart';
import 'package:test/test.dart';

/// The text of each comment that [nixComments] finds in [source].
List<String> commentsOf(String source) => [
  for (final c in nixComments(source)) source.substring(c.start, c.end),
];

void main() {
  group('nixComments', () {
    test('a # comment runs to the end of the line', () {
      expect(commentsOf('a = 1; # one\nb = 2;\n# two'), ['# one', '# two']);
    });

    test('a /* */ comment can span lines', () {
      expect(commentsOf('a = /* x\ny */ 1;'), ['/* x\ny */']);
    });

    test('# and /* in a "..." string are not comments', () {
      expect(commentsOf('url = "https://example.com/#a /* b"; # c'), ['# c']);
    });

    test(r'\" does not end a "..." string', () {
      expect(commentsOf(r'a = "x\" # y"; # z'), ['# z']);
    });

    test("# in a ''...'' string is not a comment", () {
      expect(commentsOf("script = ''\n  # bash comment\n''; # nix comment"), [
        '# nix comment',
      ]);
    });

    test(r"''' and ''$ do not end a ''...'' string", () {
      expect(commentsOf(r"a = '' ''' # x ''${y} # z ''; # c"), ['# c']);
    });

    test(r"''\ escapes the next character in a ''...'' string", () {
      expect(commentsOf(r"a = '' ''\'' # x ''; # c"), ['# c']);
    });

    test('an interpolation is code: its strings and comments count', () {
      expect(commentsOf(r'a = "${ { b = "#"; }.b /* c */ }"; # d'), [
        '/* c */',
        '# d',
      ]);
      expect(
        commentsOf(
          r"a = '' ${ x # c"
          "\n"
          r" } # not a comment ''; # d",
        ),
        ['# c', '# d'],
      );
    });

    test(r'$${ is not an interpolation', () {
      expect(commentsOf(r'a = "$${ # x }"; # c'), ['# c']);
      expect(commentsOf(r"a = '' $${ # x } ''; # c"), ['# c']);
    });

    test("'' after an identifier character is part of the identifier", () {
      expect(commentsOf("let a'' = 1; in a'' # c"), ['# c']);
    });

    test('an unterminated string or comment runs to the end', () {
      expect(commentsOf('a = "x # y'), isEmpty);
      expect(commentsOf('a = 1; /* x'), ['/* x']);
    });

    test('isInNixComment', () {
      const source = 'a = "#"; # c';
      final comments = nixComments(source);
      expect(isInNixComment(comments, source.indexOf('"#"') + 1), isFalse);
      expect(isInNixComment(comments, source.indexOf('# c')), isTrue);
      expect(isInNixComment(comments, source.length - 1), isTrue);
    });
  });

  group('nixContextAt', () {
    /// The context of the first placeholder in [source].
    NixContext contextOf(String source) =>
        nixContextAt(source, source.indexOf('[%%'));

    test('in code', () {
      expect(contextOf('[%%x%%]'), NixContext.code);
      expect(contextOf('a = [ [%%x%%] ];'), NixContext.code);
      expect(contextOf('imports = [ ./[%%nodeName%%].nix ];'), NixContext.code);
      expect(contextOf('a = "b"; c = [%%x%%];'), NixContext.code);
    });

    test('in a "..." string', () {
      expect(contextOf('a = "[%%x%%]";'), NixContext.string);
      expect(contextOf(r'a = "\"[%%x%%]";'), NixContext.string);
      expect(contextOf(r'a = "${b}[%%x%%]";'), NixContext.string);
    });

    test("in a ''...'' string", () {
      expect(contextOf("a = ''[%%x%%]'';"), NixContext.indentedString);
      expect(contextOf("a = ''\n  # b\n  [%%x%%]'';"),
          NixContext.indentedString);
      expect(contextOf(r"a = '' ''$[%%x%%] '';"), NixContext.indentedString);
      expect(contextOf(r"a = '' '''[%%x%%] '';"), NixContext.indentedString);
    });

    test('in an interpolation it is code, and a string in it a string', () {
      expect(contextOf(r'a = "${ [%%x%%] }";'), NixContext.code);
      expect(contextOf(r"a = ''${ [%%x%%] }'';"), NixContext.code);
      expect(contextOf(r"a = ''${ b { c = 1; } [%%x%%] }'';"), NixContext.code);
      expect(contextOf(r"""a = ''${ f "[%%x%%]" }'';"""), NixContext.string);
    });

    test('in a comment', () {
      expect(contextOf('a = 1; # [%%x%%]'), NixContext.comment);
      expect(contextOf('/* [%%x%%] */ a = 1;'), NixContext.comment);
      expect(contextOf('/* b */ a = [%%x%%];'), NixContext.code);
    });

    test("after a'' (an identifier) it is code", () {
      expect(contextOf("let a'' = 1; in [ a'' [%%x%%] ]"), NixContext.code);
    });
  });

  test('nixTokens has no gaps, also for an unterminated text', () {
    for (final source in [
      '',
      r'''a = "\"$$${b}" + ''x''$ ''\n $${ ''; # c''',
      r'a = "\',
      r"a = ''b''\",
      'a = /* b',
    ]) {
      var end = 0;
      for (final token in nixTokens(source)) {
        expect(token.start, end);
        expect(token.end, greaterThan(token.start));
        end = token.end;
      }
      expect(end, source.length);
    }
  });

  test('nixTokenIndexAt', () {
    final tokens = nixTokens(r'"\"a"'); // `"`, `\"`, `a`, `"`
    expect([for (var i = 0; i < 5; i++) nixTokenIndexAt(tokens, i)],
        [0, 1, 1, 2, 3]);
    expect(() => nixTokenIndexAt(tokens, 5), throwsRangeError);
    expect(() => nixTokenIndexAt(const [], 0), throwsRangeError);
  });
}
