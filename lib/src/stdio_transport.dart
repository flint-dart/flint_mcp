import 'dart:convert';
import 'dart:io';

import 'mcp_server.dart';
import 'mcp_types.dart';

/// Stdio transport so any [McpServer] can also run locally for desktop/CLI
/// MCP clients (Claude Desktop, Cursor, Antigravity, etc.).
extension McpStdioTransport on McpServer {
  /// Reads newline-delimited JSON-RPC 2.0 messages from [input] (default
  /// `stdin`) and writes responses to [output] (default `stdout`).
  Future<void> serveStdio({
    Stream<List<int>>? input,
    IOSink? output,
  }) async {
    final stream = (input ?? stdin)
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final sink = output ?? stdout;
    final sessionId = createSession();
    final ctx = McpToolContext(sessionId: sessionId);

    await for (final line in stream) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;

      dynamic response;
      try {
        final payload = jsonDecode(trimmed);
        response = await handleJsonRpc(payload, context: ctx);
      } catch (e) {
        response = <String, dynamic>{
          'jsonrpc': '2.0',
          'id': null,
          'error': <String, dynamic>{
            'code': -32700,
            'message': 'Parse error: $e',
          },
        };
      }

      if (response != null) {
        sink.writeln(jsonEncode(response));
        await sink.flush();
      }
    }
  }
}
