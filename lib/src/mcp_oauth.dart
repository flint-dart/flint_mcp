import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'mcp_auth.dart';

/// Callback that verifies a user's email/username and password during the
/// OAuth 2.1 login & consent flow. Return a non-null [McpPrincipal] on success.
typedef McpCredentialVerifier = FutureOr<McpPrincipal?> Function(
  String email,
  String password,
);

/// Registered OAuth client record (static or dynamically registered via RFC 7591).
class McpOAuthClient {
  const McpOAuthClient({
    required this.clientId,
    required this.clientName,
    required this.redirectUris,
    this.clientSecret,
  });

  final String clientId;
  final String clientName;
  final List<String> redirectUris;
  final String? clientSecret;
}

class _AuthCodeRecord {
  const _AuthCodeRecord({
    required this.code,
    required this.clientId,
    required this.redirectUri,
    required this.principal,
    required this.scopes,
    required this.expiresAt,
    this.codeChallenge,
    this.codeChallengeMethod,
  });

  final String code;
  final String clientId;
  final String redirectUri;
  final McpPrincipal principal;
  final List<String> scopes;
  final DateTime expiresAt;
  final String? codeChallenge;
  final String? codeChallengeMethod;
}

/// Built-in OAuth 2.1 + PKCE Authorization Server for [McpServer].
///
/// Implements:
/// - RFC 9728 Protected Resource Metadata (`/.well-known/oauth-protected-resource`)
/// - RFC 8414 Authorization Server Metadata (`/.well-known/oauth-authorization-server`)
/// - RFC 7591 Dynamic Client Registration (`/oauth/register`)
/// - RFC 7636 PKCE (`S256`) Authorization Code Flow (`/oauth/authorize` + `/oauth/token`)
/// - Stateless HMAC-SHA256 JWT `access_token` & `refresh_token`
class McpOAuthProvider {
  McpOAuthProvider({
    required this.signingSecret,
    required this.verifyCredentials,
    this.appName = 'Flint App',
    this.scopesSupported = const <String>['openid', 'profile', 'mcp:tools'],
    this.accessTokenTtl = const Duration(hours: 2),
    this.refreshTokenTtl = const Duration(days: 30),
    this.authCodeTtl = const Duration(minutes: 5),
    this.requirePkce = true,
    this.oauthPathPrefix = '/oauth',
    this.authorizePageComponent,
    List<McpOAuthClient> staticClients = const <McpOAuthClient>[],
  }) {
    if (signingSecret.trim().length < 16) {
      throw ArgumentError(
        'McpOAuthProvider signingSecret must be at least 16 characters.',
      );
    }
    for (final client in staticClients) {
      _clients[client.clientId] = client;
    }
  }

  final String signingSecret;
  final McpCredentialVerifier verifyCredentials;
  final String appName;
  final List<String> scopesSupported;
  final Duration accessTokenTtl;
  final Duration refreshTokenTtl;
  final Duration authCodeTtl;
  final bool requirePkce;
  final String oauthPathPrefix;

  /// Optional Flint UI component used to render the OAuth authorization page.
  /// The component receives OAuth form fields as props. When omitted, the
  /// adapter serves its built-in HTML authorization page.
  final String? authorizePageComponent;

  final Map<String, McpOAuthClient> _clients = <String, McpOAuthClient>{};
  final Map<String, _AuthCodeRecord> _codes = <String, _AuthCodeRecord>{};
  final Random _random = Random.secure();

  String get normalizedPrefix {
    var p = oauthPathPrefix.trim();
    if (p.isEmpty || p == '/') return '/oauth';
    if (!p.startsWith('/')) p = '/$p';
    if (p.endsWith('/')) p = p.substring(0, p.length - 1);
    return p;
  }

  /// RFC 9728 Protected Resource Metadata JSON.
  Map<String, dynamic> protectedResourceMetadata({
    required String publicUrl,
    required String mcpPath,
  }) {
    final base = _trimSlash(publicUrl);
    return <String, dynamic>{
      'resource': '$base$mcpPath',
      'authorization_servers': <String>[base],
      'bearer_methods_supported': const <String>['header'],
      'scopes_supported': scopesSupported,
    };
  }

  /// RFC 8414 Authorization Server Metadata JSON.
  Map<String, dynamic> authorizationServerMetadata({
    required String publicUrl,
  }) {
    final base = _trimSlash(publicUrl);
    final prefix = normalizedPrefix;
    return <String, dynamic>{
      'issuer': base,
      'authorization_endpoint': '$base$prefix/authorize',
      'token_endpoint': '$base$prefix/token',
      'registration_endpoint': '$base$prefix/register',
      'response_types_supported': const <String>['code'],
      'grant_types_supported': const <String>[
        'authorization_code',
        'refresh_token',
      ],
      'code_challenge_methods_supported': const <String>['S256'],
      'token_endpoint_auth_methods_supported': const <String>[
        'none',
        'client_secret_post',
        'client_secret_basic',
      ],
      'scopes_supported': scopesSupported,
    };
  }

  /// RFC 7591 Dynamic Client Registration (used automatically by ChatGPT MCP).
  Map<String, dynamic> registerClient(Map<String, dynamic> body) {
    final rawRedirects = body['redirect_uris'];
    final redirectUris = rawRedirects is List
        ? rawRedirects
            .map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : <String>[];
    if (redirectUris.isEmpty) {
      throw const FormatException('redirect_uris must be a non-empty list.');
    }

    final clientName =
        (body['client_name']?.toString().trim().isNotEmpty ?? false)
            ? body['client_name'].toString().trim()
            : 'MCP Client';
    final authMethod =
        (body['token_endpoint_auth_method']?.toString().trim() ?? 'none')
            .toLowerCase();

    final clientId = 'flint_${_randomHex(16)}';
    final clientSecret = authMethod == 'none' ? null : 'fcs_${_randomHex(24)}';

    final client = McpOAuthClient(
      clientId: clientId,
      clientName: clientName,
      redirectUris: redirectUris,
      clientSecret: clientSecret,
    );
    _clients[clientId] = client;

    return <String, dynamic>{
      'client_id': client.clientId,
      if (client.clientSecret != null) 'client_secret': client.clientSecret,
      'client_name': client.clientName,
      'redirect_uris': client.redirectUris,
      'grant_types': const <String>['authorization_code', 'refresh_token'],
      'response_types': const <String>['code'],
      'token_endpoint_auth_method':
          client.clientSecret == null ? 'none' : authMethod,
      'client_id_issued_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    };
  }

  /// Resolves a client by [clientId], allowing trusted ChatGPT/OpenAI redirect
  /// URIs even if the client was created externally (e.g. Custom GPT OAuth).
  McpOAuthClient? resolveClient(String clientId, String redirectUri) {
    final existing = _clients[clientId];
    if (existing != null) {
      if (existing.redirectUris.isEmpty ||
          existing.redirectUris.contains(redirectUri)) {
        return existing;
      }
      return null;
    }

    // Allow OpenAI / ChatGPT OAuth callbacks when client_id is provided.
    final uri = Uri.tryParse(redirectUri);
    if (uri != null &&
        uri.scheme == 'https' &&
        (uri.host == 'chatgpt.com' ||
            uri.host.endsWith('.chatgpt.com') ||
            uri.host == 'chat.openai.com' ||
            uri.host == 'platform.openai.com')) {
      final dynamicClient = McpOAuthClient(
        clientId: clientId,
        clientName: 'ChatGPT',
        redirectUris: <String>[redirectUri],
      );
      _clients[clientId] = dynamicClient;
      return dynamicClient;
    }
    return null;
  }

  /// Issues a short-lived single-use authorization code after user login.
  String createAuthorizationCode({
    required String clientId,
    required String redirectUri,
    required McpPrincipal principal,
    required List<String> scopes,
    String? codeChallenge,
    String? codeChallengeMethod,
  }) {
    _purgeExpiredCodes();
    final code = _randomHex(24);
    _codes[code] = _AuthCodeRecord(
      code: code,
      clientId: clientId,
      redirectUri: redirectUri,
      principal: principal,
      scopes: scopes,
      expiresAt: DateTime.now().add(authCodeTtl),
      codeChallenge: codeChallenge,
      codeChallengeMethod: codeChallengeMethod,
    );
    return code;
  }

  /// Exchanges an authorization `code` (with PKCE verification) or a
  /// `refresh_token` for a signed JWT `access_token` + `refresh_token`.
  Map<String, dynamic> exchangeToken({
    required String grantType,
    required String publicUrl,
    String? code,
    String? redirectUri,
    String? clientId,
    String? clientSecret,
    String? codeVerifier,
    String? refreshToken,
  }) {
    final issuer = _trimSlash(publicUrl);

    if (grantType == 'authorization_code') {
      _purgeExpiredCodes();
      final record = code != null ? _codes.remove(code) : null;
      if (record == null) {
        throw const _OAuthException(
          'invalid_grant',
          'Authorization code is invalid or expired.',
        );
      }
      if (clientId != null &&
          clientId.isNotEmpty &&
          record.clientId != clientId) {
        throw const _OAuthException('invalid_client', 'Client ID mismatch.');
      }
      if (redirectUri != null &&
          redirectUri.isNotEmpty &&
          record.redirectUri != redirectUri) {
        throw const _OAuthException('invalid_grant', 'redirect_uri mismatch.');
      }

      final client = _clients[record.clientId];
      if (client?.clientSecret != null &&
          client!.clientSecret != clientSecret) {
        throw const _OAuthException(
          'invalid_client',
          'Invalid client_secret.',
        );
      }

      if (record.codeChallenge != null && record.codeChallenge!.isNotEmpty) {
        if (codeVerifier == null || codeVerifier.isEmpty) {
          throw const _OAuthException(
            'invalid_grant',
            'Missing PKCE code_verifier.',
          );
        }
        final computed = computeS256Challenge(codeVerifier);
        if (!_constantTimeEquals(computed, record.codeChallenge!)) {
          throw const _OAuthException(
            'invalid_grant',
            'PKCE code_verifier does not match code_challenge.',
          );
        }
      } else if (requirePkce) {
        throw const _OAuthException(
          'invalid_grant',
          'PKCE code_challenge is required.',
        );
      }

      return _issueTokenResponse(
        issuer: issuer,
        principal: record.principal,
        scopes: record.scopes,
      );
    }

    if (grantType == 'refresh_token') {
      if (refreshToken == null || refreshToken.isEmpty) {
        throw const _OAuthException(
          'invalid_request',
          'Missing refresh_token.',
        );
      }
      final claims = _verifyJwt(refreshToken);
      if (claims == null || claims['token_use'] != 'refresh') {
        throw const _OAuthException(
          'invalid_grant',
          'Invalid or expired refresh_token.',
        );
      }
      final principal = _principalFromClaims(claims);
      return _issueTokenResponse(
        issuer: issuer,
        principal: principal,
        scopes: principal.scopes,
      );
    }

    throw _OAuthException(
      'unsupported_grant_type',
      'Unsupported grant_type "$grantType".',
    );
  }

  /// Verifies an OAuth Bearer `access_token` issued by this provider.
  McpPrincipal? verifyAccessToken(String token) {
    final claims = _verifyJwt(token);
    if (claims == null || claims['token_use'] != 'access') {
      return null;
    }
    return _principalFromClaims(claims);
  }

  /// Computes RFC 7636 PKCE `S256` challenge from a [codeVerifier].
  static String computeS256Challenge(String codeVerifier) {
    final digest = sha256.convert(utf8.encode(codeVerifier)).bytes;
    return base64Url.encode(digest).replaceAll('=', '');
  }

  /// Renders a clean, self-contained HTML login & consent screen.
  String renderAuthorizeHtml({
    required String actionPath,
    required String clientName,
    required String clientId,
    required String redirectUri,
    required String scope,
    required String state,
    required String codeChallenge,
    required String codeChallengeMethod,
    String? errorMessage,
    String? emailPrefill,
  }) {
    final safeApp = _escapeHtml(appName);
    final safeClient = _escapeHtml(clientName);
    final safeAction = _escapeHtml(actionPath);
    final safeError = errorMessage != null && errorMessage.isNotEmpty
        ? '<div class="err">${_escapeHtml(errorMessage)}</div>'
        : '';

    return '''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Connect $safeApp</title>
<style>
  *{box-sizing:border-box}
  body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;background:#0f172a;color:#0f172a}
  .card{width:100%;max-width:420px;background:#fff;border-radius:14px;padding:28px;box-shadow:0 20px 50px rgba(0,0,0,.35)}
  h1{margin:0 0 6px;font-size:20px;font-weight:700}
  .sub{margin:0 0 20px;font-size:13px;color:#475569;line-height:1.5}
  .badge{display:inline-block;padding:3px 9px;border-radius:999px;background:#eff6ff;color:#1d4ed8;font-size:11px;font-weight:600;margin-bottom:12px}
  label{display:block;font-size:12px;font-weight:600;color:#334155;margin:12px 0 5px}
  input[type=email],input[type=password]{width:100%;padding:10px 12px;border:1px solid #cbd5e1;border-radius:8px;font-size:14px}
  input:focus{outline:none;border-color:#2563eb;box-shadow:0 0 0 3px rgba(37,99,235,.15)}
  .err{margin:0 0 14px;padding:10px 12px;border-radius:8px;background:#fef2f2;border:1px solid #fecaca;color:#b91c1c;font-size:13px}
  .actions{margin-top:20px;display:flex;gap:10px}
  button{flex:1;padding:11px 14px;border-radius:8px;font-size:14px;font-weight:600;cursor:pointer;border:1px solid transparent}
  .primary{background:#2563eb;color:#fff}
  .primary:hover{background:#1d4ed8}
  .ghost{background:#f8fafc;color:#334155;border-color:#cbd5e1}
  .foot{margin-top:16px;font-size:11px;color:#64748b;text-align:center}
</style>
</head>
<body>
  <div class="card">
    <div class="badge">OAuth 2.1 &bull; $safeApp</div>
    <h1>Sign in to $safeApp</h1>
    <p class="sub"><strong>$safeClient</strong> is requesting permission to access your account tools (<code>${_escapeHtml(scope.isEmpty ? 'mcp:tools' : scope)}</code>).</p>
    $safeError
    <form method="post" action="$safeAction">
      <input type="hidden" name="client_id" value="${_escapeHtml(clientId)}">
      <input type="hidden" name="redirect_uri" value="${_escapeHtml(redirectUri)}">
      <input type="hidden" name="scope" value="${_escapeHtml(scope)}">
      <input type="hidden" name="state" value="${_escapeHtml(state)}">
      <input type="hidden" name="code_challenge" value="${_escapeHtml(codeChallenge)}">
      <input type="hidden" name="code_challenge_method" value="${_escapeHtml(codeChallengeMethod)}">
      <label for="email">Email</label>
      <input id="email" name="email" type="email" value="${_escapeHtml(emailPrefill ?? '')}" required autocomplete="username">
      <label for="password">Password</label>
      <input id="password" name="password" type="password" required autocomplete="current-password">
      <div class="actions">
        <button type="submit" name="decision" value="deny" class="ghost" formnovalidate>Cancel</button>
        <button type="submit" name="decision" value="allow" class="primary">Sign In &amp; Allow</button>
      </div>
    </form>
    <div class="foot">You will be redirected back to $safeClient after signing in.</div>
  </div>
</body>
</html>''';
  }

  Map<String, dynamic> _issueTokenResponse({
    required String issuer,
    required McpPrincipal principal,
    required List<String> scopes,
  }) {
    final accessToken = _signJwt(
      issuer: issuer,
      principal: principal,
      scopes: scopes,
      tokenUse: 'access',
      ttl: accessTokenTtl,
    );
    final refreshToken = _signJwt(
      issuer: issuer,
      principal: principal,
      scopes: scopes,
      tokenUse: 'refresh',
      ttl: refreshTokenTtl,
    );
    return <String, dynamic>{
      'access_token': accessToken,
      'token_type': 'Bearer',
      'expires_in': accessTokenTtl.inSeconds,
      'refresh_token': refreshToken,
      'scope': scopes.join(' '),
    };
  }

  String _signJwt({
    required String issuer,
    required McpPrincipal principal,
    required List<String> scopes,
    required String tokenUse,
    required Duration ttl,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final header = _b64Url(utf8.encode(jsonEncode(<String, dynamic>{
      'alg': 'HS256',
      'typ': 'JWT',
    })));
    final payload = _b64Url(utf8.encode(jsonEncode(<String, dynamic>{
      'iss': issuer,
      'sub': principal.id,
      if (principal.email != null) 'email': principal.email,
      if (principal.name != null) 'name': principal.name,
      'scopes': scopes,
      if (principal.metadata.isNotEmpty) 'metadata': principal.metadata,
      'token_use': tokenUse,
      'iat': now,
      'exp': now + ttl.inSeconds,
    })));
    final sigInput = '$header.$payload';
    final hmac = Hmac(sha256, utf8.encode(signingSecret));
    final sig = _b64Url(hmac.convert(utf8.encode(sigInput)).bytes);
    return '$sigInput.$sig';
  }

  Map<String, dynamic>? _verifyJwt(String token) {
    final parts = token.split('.');
    if (parts.length != 3) return null;
    final sigInput = '${parts[0]}.${parts[1]}';
    final hmac = Hmac(sha256, utf8.encode(signingSecret));
    final expectedSig = _b64Url(hmac.convert(utf8.encode(sigInput)).bytes);
    if (!_constantTimeEquals(expectedSig, parts[2])) return null;

    try {
      final padded = base64Url.normalize(parts[1]);
      final decoded = jsonDecode(utf8.decode(base64Url.decode(padded)));
      if (decoded is! Map<String, dynamic>) return null;
      final exp = (decoded['exp'] as num?)?.toInt() ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      if (exp <= now) return null;
      return decoded;
    } catch (_) {
      return null;
    }
  }

  McpPrincipal _principalFromClaims(Map<String, dynamic> claims) {
    final rawScopes = claims['scopes'];
    final scopes = rawScopes is List
        ? rawScopes.map((e) => e.toString()).toList()
        : const <String>[];
    final rawMeta = claims['metadata'];
    final metadata = rawMeta is Map
        ? Map<String, dynamic>.from(rawMeta)
        : const <String, dynamic>{};
    return McpPrincipal(
      id: claims['sub']?.toString() ?? '',
      email: claims['email']?.toString(),
      name: claims['name']?.toString(),
      scopes: scopes,
      metadata: metadata,
    );
  }

  void _purgeExpiredCodes() {
    final now = DateTime.now();
    _codes.removeWhere((_, rec) => rec.expiresAt.isBefore(now));
  }

  String _randomHex(int byteLength) {
    final bytes = List<int>.generate(byteLength, (_) => _random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static String _b64Url(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  static String _trimSlash(String url) =>
      url.endsWith('/') ? url.substring(0, url.length - 1) : url;

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static String _escapeHtml(String value) {
    return value
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&#39;');
  }
}

class _OAuthException implements Exception {
  const _OAuthException(this.error, this.description);
  final String error;
  final String description;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'error': error,
        'error_description': description,
      };
}

/// Public helper for formatting OAuth token errors.
Map<String, dynamic> formatOAuthError(Object error) {
  if (error is _OAuthException) {
    return error.toJson();
  }
  return <String, dynamic>{
    'error': 'invalid_request',
    'error_description': error.toString(),
  };
}
