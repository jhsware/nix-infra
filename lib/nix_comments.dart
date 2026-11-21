/// A comment in a Nix source text: the characters from [start] (inclusive)
/// to [end] (exclusive).
typedef NixComment = ({int start, int end});

enum _Context { code, string, indentedString }

/// A character that can be part of a Nix identifier (`a''` is one
/// identifier, not `a` followed by a string).
final _identifierChar = RegExp(r"[A-Za-z0-9_'\-]");

/// The comments in the Nix source text [source], in order.
///
/// nix-infra uses this to leave the `[%%...%%]` placeholders in comments
/// alone. It is not a Nix parser: it follows only the parts of the Nix lexer
/// that decide whether a `#` or `/*` starts a comment.
///
/// - `# ...` runs to the end of the line, `/* ... */` to the first `*/`
///   (Nix has no nested block comments).
/// - In a `"..."` string, `\` escapes the next character.
/// - In a `''...''` string, `'''`, `''$` and `''\<char>` are escapes and
///   `''` ends the string.
/// - In both kinds of string, `${` starts an interpolation. It is code, with
///   its own strings and comments, up to the matching `}`. `$$` is two
///   literal characters, so `$${` is not an interpolation.
/// - `''` right after an identifier character is part of the identifier.
///
/// An unterminated string or comment runs to the end of the text.
List<NixComment> nixComments(String source) {
  final comments = <NixComment>[];
  // The open contexts, innermost last. The first entry is the top-level
  // code; a later code entry is the code of an interpolation.
  final contexts = <_Context>[_Context.code];
  // For each entry of [contexts]: the `{` that are open in it.
  final openBraces = <int>[0];

  void enter(_Context context) {
    contexts.add(context);
    openBraces.add(0);
  }

  void leave() {
    contexts.removeLast();
    openBraces.removeLast();
  }

  final length = source.length;
  var i = 0;
  while (i < length) {
    final c = source[i];
    switch (contexts.last) {
      case _Context.code:
        if (c == '#') {
          final newline = source.indexOf('\n', i);
          final end = newline == -1 ? length : newline;
          comments.add((start: i, end: end));
          i = end;
        } else if (source.startsWith('/*', i)) {
          final commentEnd = source.indexOf('*/', i + 2);
          final end = commentEnd == -1 ? length : commentEnd + 2;
          comments.add((start: i, end: end));
          i = end;
        } else if (c == '"') {
          enter(_Context.string);
          i++;
        } else if (source.startsWith("''", i) &&
            (i == 0 || !_identifierChar.hasMatch(source[i - 1]))) {
          enter(_Context.indentedString);
          i += 2;
        } else if (c == '{') {
          openBraces[openBraces.length - 1]++;
          i++;
        } else if (c == '}') {
          if (openBraces.last > 0) {
            openBraces[openBraces.length - 1]--;
          } else if (contexts.length > 1) {
            leave(); // The end of an interpolation.
          }
          i++;
        } else {
          i++;
        }
      case _Context.string:
        if (c == r'\' || source.startsWith(r'$$', i)) {
          i += 2;
        } else if (source.startsWith(r'${', i)) {
          enter(_Context.code);
          i += 2;
        } else if (c == '"') {
          leave();
          i++;
        } else {
          i++;
        }
      case _Context.indentedString:
        if (source.startsWith("'''", i) || source.startsWith(r"''$", i)) {
          i += 3;
        } else if (source.startsWith(r"''\", i)) {
          i += 4;
        } else if (source.startsWith("''", i)) {
          leave();
          i += 2;
        } else if (source.startsWith(r'$$', i)) {
          i += 2;
        } else if (source.startsWith(r'${', i)) {
          enter(_Context.code);
          i += 2;
        } else {
          i++;
        }
    }
  }
  return comments;
}

/// True when [offset] is inside one of [comments].
bool isInNixComment(List<NixComment> comments, int offset) =>
    comments.any((c) => offset >= c.start && offset < c.end);
