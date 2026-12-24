/// A comment in a Nix source text: the characters from [start] (inclusive)
/// to [end] (exclusive).
typedef NixComment = ({int start, int end});

/// What a place in a Nix source text is part of.
enum NixContext {
  /// An expression, at the top level or in an interpolation (`${...}`).
  code,

  /// A `"..."` string.
  string,

  /// A `''...''` string.
  indentedString,

  /// A `# ...` or `/* ... */` comment.
  comment,
}

/// A piece of a Nix source text that is read as one: the characters from
/// [start] (inclusive) to [end] (exclusive), and the context they are read
/// in. Most tokens are one character; an escape such as `\"` or `''$`, `$$`
/// and a whole comment are one token each. A quote or a `${` that starts
/// something belongs to the context around it.
typedef NixToken = ({NixContext context, int start, int end});

/// A character that can be part of a Nix identifier (`a''` is one
/// identifier, not `a` followed by a string).
final _identifierChar = RegExp(r"[A-Za-z0-9_'\-]");

/// The Nix source text [source] as tokens, in order and without gaps.
///
/// nix-infra uses this to replace the `[%%...%%]` placeholders: to leave
/// those in comments alone, and to escape a value for the place where it
/// stands. It is not a Nix parser: it follows only the parts of the Nix lexer
/// that decide where strings, interpolations and comments start and end.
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
List<NixToken> nixTokens(String source) {
  final tokens = <NixToken>[];
  // The open contexts, innermost last. The first entry is the top-level
  // code; a later code entry is the code of an interpolation.
  final contexts = <NixContext>[NixContext.code];
  // For each entry of [contexts]: the `{` that are open in it.
  final openBraces = <int>[0];

  void enter(NixContext context) {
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
    final start = i;
    var context = contexts.last;
    switch (context) {
      case NixContext.code:
        if (c == '#') {
          final newline = source.indexOf('\n', i);
          context = NixContext.comment;
          i = newline == -1 ? length : newline;
        } else if (source.startsWith('/*', i)) {
          final commentEnd = source.indexOf('*/', i + 2);
          context = NixContext.comment;
          i = commentEnd == -1 ? length : commentEnd + 2;
        } else if (c == '"') {
          enter(NixContext.string);
          i++;
        } else if (source.startsWith("''", i) &&
            (i == 0 || !_identifierChar.hasMatch(source[i - 1]))) {
          enter(NixContext.indentedString);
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
      case NixContext.string:
        if (c == r'\' || source.startsWith(r'$$', i)) {
          i += 2;
        } else if (source.startsWith(r'${', i)) {
          enter(NixContext.code);
          i += 2;
        } else if (c == '"') {
          leave();
          i++;
        } else {
          i++;
        }
      case NixContext.indentedString:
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
          enter(NixContext.code);
          i += 2;
        } else {
          i++;
        }
      case NixContext.comment:
        // A comment is one token: it is never an open context.
        throw StateError('unreachable');
    }
    // An escape at the end of an unterminated string may lack its character.
    if (i > length) i = length;
    tokens.add((context: context, start: start, end: i));
  }
  return tokens;
}

/// The index in [tokens] (see [nixTokens]) of the token that holds [offset].
int nixTokenIndexAt(List<NixToken> tokens, int offset) {
  RangeError.checkValueInInterval(
      offset, 0, tokens.isEmpty ? -1 : tokens.last.end - 1, 'offset');
  var low = 0;
  var high = tokens.length - 1;
  while (low < high) {
    final middle = (low + high) ~/ 2;
    if (tokens[middle].end <= offset) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  return low;
}

/// The context of the character at [offset] in the Nix source text [source].
NixContext nixContextAt(String source, int offset) {
  final tokens = nixTokens(source);
  return tokens[nixTokenIndexAt(tokens, offset)].context;
}

/// The comments in the Nix source text [source], in order (see [nixTokens]).
List<NixComment> nixComments(String source) => [
      for (final token in nixTokens(source))
        if (token.context == NixContext.comment)
          (start: token.start, end: token.end),
    ];

/// True when [offset] is inside one of [comments].
bool isInNixComment(List<NixComment> comments, int offset) =>
    comments.any((c) => offset >= c.start && offset < c.end);
