import 'package:mcp_dart/mcp_dart.dart';

import 'call_log.dart';

CallToolResult callToolText(String text) {
  return CallToolResult.fromContent(content: [TextContent(text: text)]);
}

/// An answer that says why the call failed, without `isError`.
CallToolResult callToolProblem(String text) {
  reportError();
  return callToolText(text);
}

/// An answer that says why a check refused the call, without `isError`.
CallToolResult callToolRefusal(String text) {
  reportRefusal();
  return callToolText(text);
}
