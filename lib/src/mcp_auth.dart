import 'dart:async';

/// Authenticated caller identity attached to an MCP or Action request.
class McpPrincipal {
  const McpPrincipal({
    required this.id,
    this.email,
    this.name,
    this.scopes = const <String>[],
    this.metadata = const <String, dynamic>{},
  });

  final String id;
  final String? email;
  final String? name;
  final List<String> scopes;
  final Map<String, dynamic> metadata;

  bool hasScope(String scope) => scopes.contains(scope) || scopes.contains('*');
}

/// Result returned by an [McpAuthenticator].
class McpAuthResult {
  const McpAuthResult.authenticated(this.principal)
      : isAuthenticated = true,
        errorMessage = null;

  const McpAuthResult.unauthenticated([this.errorMessage = 'Unauthorized'])
      : isAuthenticated = false,
        principal = null;

  final bool isAuthenticated;
  final McpPrincipal? principal;
  final String? errorMessage;
}

/// Validates incoming HTTP headers before executing MCP or Action calls.
typedef McpAuthenticator = FutureOr<McpAuthResult> Function(
  Map<String, String> headers,
);

/// Built-in authentication helpers for [McpServer].
class McpAuth {
  McpAuth._();

  /// Extracts a `Bearer <token>` from the `Authorization` header and passes it
  /// to [verify]. Return a non-null [McpPrincipal] to allow access.
  static McpAuthenticator bearerToken(
    FutureOr<McpPrincipal?> Function(String token) verify,
  ) {
    return (headers) async {
      final raw = _headerCaseInsensitive(headers, 'authorization');
      if (raw == null || raw.trim().isEmpty) {
        return const McpAuthResult.unauthenticated(
          'Missing Authorization: Bearer <token> header.',
        );
      }
      final trimmed = raw.trim();
      if (!trimmed.toLowerCase().startsWith('bearer ')) {
        return const McpAuthResult.unauthenticated(
          'Authorization header must use Bearer scheme.',
        );
      }
      final token = trimmed.substring(7).trim();
      if (token.isEmpty) {
        return const McpAuthResult.unauthenticated('Empty bearer token.');
      }
      final principal = await verify(token);
      if (principal == null) {
        return const McpAuthResult.unauthenticated('Invalid or expired token.');
      }
      return McpAuthResult.authenticated(principal);
    };
  }

  /// Validates a static or dynamic API key from [headerName] (default: `x-api-key`)
  /// or `Authorization: Bearer <key>`.
  static McpAuthenticator apiKey(
    FutureOr<McpPrincipal?> Function(String key) verify, {
    String headerName = 'x-api-key',
  }) {
    return (headers) async {
      var key = _headerCaseInsensitive(headers, headerName)?.trim();
      if (key == null || key.isEmpty) {
        final auth = _headerCaseInsensitive(headers, 'authorization')?.trim();
        if (auth != null && auth.toLowerCase().startsWith('bearer ')) {
          key = auth.substring(7).trim();
        }
      }
      if (key == null || key.isEmpty) {
        return McpAuthResult.unauthenticated(
          'Missing API key in "$headerName" or Authorization header.',
        );
      }
      final principal = await verify(key);
      if (principal == null) {
        return const McpAuthResult.unauthenticated('Invalid API key.');
      }
      return McpAuthResult.authenticated(principal);
    };
  }

  static String? _headerCaseInsensitive(
    Map<String, String> headers,
    String target,
  ) {
    final lower = target.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lower) {
        return entry.value;
      }
    }
    return null;
  }
}
