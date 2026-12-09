import 'dart:convert';
import 'dart:io';

import 'mcp_auth.dart';
import 'mcp_server.dart';
import 'mcp_types.dart';

/// Thrown by [McpStdioTransport.serveStdio] when authentication is required
/// and startup credential verification fails.
class McpStdioAuthException implements Exception {
  const McpStdioAuthException(this.message);

  final String message;

  @override
  String toString() => 'McpStdioAuthException: $message';
}

/// Stdio transport so any [McpServer] can also run locally for desktop/CLI
/// MCP clients (Claude Desktop, Cursor, Antigravity, etc.).
extension McpStdioTransport on McpServer {
  /// Reads newline-delimited JSON-RPC 2.0 messages from [input] (default
  /// `stdin`) and writes responses to [output] (default `stdout`).
  ///
  /// Authentication for stdio sessions:
  /// - Pass [principal] directly if you already resolved the caller identity.
  /// - Or pass [apiKey] / [bearerToken] / [headers] (for example read from
  ///   `Platform.environment['MY_API_KEY']`) and the server's [authenticator]
  ///   will validate it once at startup.
  /// - When [authenticator] is configured and [requireAuth] is `true`
  ///   (default), startup throws [McpStdioAuthException] if authentication
  ///   fails so unauthenticated stdio processes fail fast.
  Future<void> serveStdio({
    Stream<List<int>>? input,
    IOSink? output,
    McpPrincipal? principal,
    String? apiKey,
    String? bearerToken,
    Map<String, String> headers = const <String, String>{},
    bool requireAuth = true,
  }) async {
    final effectiveHeaders = <String, String>{};
    headers.forEach((k, v) {
      effectiveHeaders[k.toLowerCase()] = v;
    });
    if (bearerToken != null && bearerToken.trim().isNotEmpty) {
      effectiveHeaders['authorization'] = 'Bearer ${bearerToken.trim()}';
    }
    if (apiKey != null && apiKey.trim().isNotEmpty) {
      final trimmedKey = apiKey.trim();
      effectiveHeaders.putIfAbsent('x-api-key', () => trimmedKey);
      effectiveHeaders.putIfAbsent('authorization', () => 'Bearer $trimmedKey');
    }

    McpPrincipal? resolvedPrincipal = principal;
    if (resolvedPrincipal == null && authenticator != null) {
      final hasCredentials = effectiveHeaders.isNotEmpty;
      if (requireAuth || hasCredentials) {
        final authResult = await authenticate(effectiveHeaders);
        if (!authResult.isAuthenticated) {
          throw McpStdioAuthException(
            authResult.errorMessage ?? 'Unauthorized stdio MCP session.',
          );
        }
        resolvedPrincipal = authResult.principal;
      }
    }

    final stream = (input ?? stdin)
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final sink = output ?? stdout;
    final sessionId = createSession();
    final ctx = McpToolContext(
      principal: resolvedPrincipal,
      sessionId: sessionId,
      headers: effectiveHeaders,
    );

    try {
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
    } finally {
      closeSession(sessionId);
    }
  }
}
