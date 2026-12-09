import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Generated MCP API key pair for storing hashed keys in a database.
///
/// Show [rawKey] to the user once at creation time, store [keyPrefix] for
/// display in admin UIs, and persist only [keyHash] (SHA-256).
class McpApiKeyPair {
  const McpApiKeyPair({
    required this.rawKey,
    required this.keyPrefix,
    required this.keyHash,
  });

  final String rawKey;
  final String keyPrefix;
  final String keyHash;
}

/// Cryptographic helpers for generating, hashing, and verifying MCP API keys.
class McpApiKey {
  McpApiKey._();

  static final Random _random = Random.secure();

  /// Generates a high-entropy prefixed API key (e.g. `phr_live_<36-hex-chars>`).
  static McpApiKeyPair generate({
    String prefix = 'mcp_live',
    int randomBytes = 18,
    int displayPrefixLength = 14,
  }) {
    if (randomBytes < 16) {
      throw ArgumentError.value(
        randomBytes,
        'randomBytes',
        'Must be at least 16 bytes for adequate entropy.',
      );
    }
    final cleanPrefix = prefix.trim().replaceAll(RegExp(r'_+$'), '');
    final bytes = List<int>.generate(randomBytes, (_) => _random.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final rawKey = cleanPrefix.isEmpty ? hex : '${cleanPrefix}_$hex';
    final keyPrefix = rawKey.length <= displayPrefixLength
        ? rawKey
        : rawKey.substring(0, displayPrefixLength);
    return McpApiKeyPair(
      rawKey: rawKey,
      keyPrefix: keyPrefix,
      keyHash: hash(rawKey),
    );
  }

  /// Computes a SHA-256 hex digest of a raw API key for safe DB storage/lookup.
  static String hash(String rawKey) {
    return sha256.convert(utf8.encode(rawKey.trim())).toString();
  }

  /// Constant-time verification of [rawKey] against a stored SHA-256 [expectedHash].
  static bool verifyHash(String rawKey, String expectedHash) {
    final actual = utf8.encode(hash(rawKey));
    final expected = utf8.encode(expectedHash.trim().toLowerCase());
    if (actual.length != expected.length) return false;
    var diff = 0;
    for (var i = 0; i < actual.length; i++) {
      diff |= actual[i] ^ expected[i];
    }
    return diff == 0;
  }
}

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
