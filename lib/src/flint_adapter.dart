import 'dart:convert';
import 'dart:io';

import 'package:flint_dart/flint_dart.dart';

import 'mcp_auth.dart';
import 'mcp_oauth.dart';
import 'mcp_server.dart';
import 'mcp_types.dart';
import 'openapi_generator.dart';

/// Mounts an [McpServer] directly onto a [Flint] HTTP application.
extension McpFlintAdapter on McpServer {
  /// Registers:
  /// 1. **Remote MCP Streamable HTTP**:
  ///    - `POST <path>` (JSON-RPC 2.0 MCP endpoint)
  ///    - `GET <path>` (Server metadata & health)
  ///    - `DELETE <path>` (Close MCP session)
  /// 2. **ChatGPT Custom GPT Actions (OpenAPI 3.1)** (when [enableOpenApiActions] is true):
  ///    - `GET <path>/openapi.json` (Auto-generated OpenAPI 3.1 schema)
  ///    - `POST <path>/actions/:toolName` (REST endpoint per registered tool)
  /// 3. **OAuth 2.1 + PKCE ("Sign in & Redirect Back")** (when [oauth] is provided):
  ///    - `GET /.well-known/oauth-protected-resource`
  ///    - `GET /.well-known/oauth-protected-resource<path>`
  ///    - `GET /.well-known/oauth-authorization-server`
  ///    - `POST <oauthPrefix>/register`
  ///    - `GET/POST <oauthPrefix>/authorize`
  ///    - `POST <oauthPrefix>/token`
  void mountOnFlint(
    Flint app, {
    String path = '/mcp',
    String? publicUrl,
    McpOAuthProvider? oauth,
    bool enableOpenApiActions = true,
    bool enableCors = true,
  }) {
    final basePath = _normalizePath(path);

    void applyCors(Response res) {
      if (!enableCors) return;
      res.raw.headers.set('Access-Control-Allow-Origin', '*');
      res.raw.headers.set(
        'Access-Control-Allow-Methods',
        'GET, POST, DELETE, OPTIONS',
      );
      res.raw.headers.set(
        'Access-Control-Allow-Headers',
        'Content-Type, Authorization, X-API-Key, Mcp-Session-Id, Accept',
      );
      res.raw.headers.set(
        'Access-Control-Expose-Headers',
        'Mcp-Session-Id, WWW-Authenticate',
      );
    }

    Map<String, String> extractHeaders(Request req) {
      final map = <String, String>{};
      req.raw.headers.forEach((name, values) {
        if (values.isNotEmpty) {
          map[name.toLowerCase()] = values.join(', ');
        }
      });
      return map;
    }

    String resolvePublicUrl(Request req) {
      if (publicUrl != null && publicUrl.trim().isNotEmpty) {
        final trimmed = publicUrl.trim();
        return trimmed.endsWith('/')
            ? trimmed.substring(0, trimmed.length - 1)
            : trimmed;
      }
      final headers = extractHeaders(req);
      final rawProto =
          headers['x-forwarded-proto']?.trim() ?? req.raw.uri.scheme;
      final proto = rawProto.isNotEmpty ? rawProto : 'http';
      final host = headers['host'] ??
          '${req.raw.uri.host}${req.raw.uri.hasPort ? ':${req.raw.uri.port}' : ''}';
      return '$proto://$host';
    }

    Future<McpAuthResult> authenticateRequest(
      Map<String, String> headers,
    ) async {
      if (oauth != null) {
        final rawAuth = headers['authorization']?.trim() ?? '';
        if (rawAuth.toLowerCase().startsWith('bearer ')) {
          final token = rawAuth.substring(7).trim();
          final oauthPrincipal = oauth.verifyAccessToken(token);
          if (oauthPrincipal != null) {
            return McpAuthResult.authenticated(oauthPrincipal);
          }
        }
        // Fall back to custom authenticator (e.g. static API key / public catalog)
        if (authenticator != null) {
          return await authenticate(headers);
        }
        return const McpAuthResult.unauthenticated(
          'Authentication required. Complete OAuth sign-in to obtain a Bearer token.',
        );
      }
      return await authenticate(headers);
    }

    void setWwwAuthenticate(Response res, Request req) {
      if (oauth == null) return;
      final url = resolvePublicUrl(req);
      res.raw.headers.set(
        'WWW-Authenticate',
        'Bearer resource_metadata="$url/.well-known/oauth-protected-resource"',
      );
    }

    // CORS preflight for MCP endpoint
    app.route('OPTIONS', basePath, (Request req, Response res) async {
      applyCors(res);
      return res.status(HttpStatus.noContent).send('');
    });

    // GET /mcp -> Server discovery / health
    app.get(basePath, (Request req, Response res) async {
      applyCors(res);
      final url = resolvePublicUrl(req);
      return res.json(<String, dynamic>{
        'name': name,
        'version': version,
        if (description != null) 'description': description,
        'protocolVersion': protocolVersion,
        'transport': 'streamable-http',
        'toolsCount': tools.length,
        'resourcesCount': resources.length,
        'promptsCount': prompts.length,
        if (enableOpenApiActions) 'openapiUrl': '$url$basePath/openapi.json',
        if (oauth != null)
          'oauthMetadataUrl': '$url/.well-known/oauth-authorization-server',
      });
    });

    // DELETE /mcp -> Close MCP session
    app.delete(basePath, (Request req, Response res) async {
      applyCors(res);
      final headers = extractHeaders(req);
      closeSession(headers['mcp-session-id']);
      return res.status(HttpStatus.noContent).send('');
    });

    // POST /mcp -> Streamable HTTP JSON-RPC 2.0 MCP endpoint
    app.post(basePath, (Request req, Response res) async {
      applyCors(res);
      final headers = extractHeaders(req);
      final auth = await authenticateRequest(headers);
      if (!auth.isAuthenticated) {
        setWwwAuthenticate(res, req);
        return res.status(HttpStatus.unauthorized).json(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': null,
          'error': <String, dynamic>{
            'code': -32001,
            'message': auth.errorMessage ?? 'Unauthorized',
          },
        });
      }

      dynamic payload;
      try {
        final rawBody = await req.body();
        if (rawBody.trim().isEmpty) {
          return res.status(HttpStatus.badRequest).json(<String, dynamic>{
            'jsonrpc': '2.0',
            'id': null,
            'error': <String, dynamic>{
              'code': -32700,
              'message': 'Parse error: empty request body.',
            },
          });
        }
        payload = jsonDecode(rawBody);
      } catch (e) {
        return res.status(HttpStatus.badRequest).json(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': null,
          'error': <String, dynamic>{
            'code': -32700,
            'message': 'Parse error: invalid JSON ($e).',
          },
        });
      }

      var sessionId = headers['mcp-session-id'];
      if (sessionId == null &&
          payload is Map<String, dynamic> &&
          payload['method'] == 'initialize') {
        sessionId = createSession();
      }
      if (sessionId != null) {
        res.raw.headers.set('Mcp-Session-Id', sessionId);
      }

      final ctx = McpToolContext(
        principal: auth.principal,
        sessionId: sessionId,
        headers: headers,
      );

      final result = await handleJsonRpc(payload, context: ctx);
      if (result == null) {
        return res.status(HttpStatus.accepted).send('');
      }
      return res.json(result);
    });

    if (enableOpenApiActions) {
      // GET /mcp/openapi.json -> ChatGPT Custom GPT Actions schema
      app.get('$basePath/openapi.json', (Request req, Response res) async {
        applyCors(res);
        final spec = McpOpenApiGenerator.generate(
          this,
          serverUrl: resolvePublicUrl(req),
          basePath: basePath,
          oauth: oauth,
        );
        return res.json(spec);
      });

      // CORS preflight for REST actions
      app.route('OPTIONS', '$basePath/actions/:toolName',
          (Request req, Response res) async {
        applyCors(res);
        return res.status(HttpStatus.noContent).send('');
      });

      // POST /mcp/actions/:toolName -> ChatGPT Custom GPT REST action execution
      app.post('$basePath/actions/:toolName', (Request req, Response res) async {
        applyCors(res);
        final headers = extractHeaders(req);
        final auth = await authenticateRequest(headers);
        if (!auth.isAuthenticated) {
          setWwwAuthenticate(res, req);
          return res.status(HttpStatus.unauthorized).json(<String, dynamic>{
            'ok': false,
            'error': auth.errorMessage ?? 'Unauthorized',
          });
        }

        final toolName = req.param('toolName') ?? '';
        Map<String, dynamic> args = <String, dynamic>{};
        try {
          final rawBody = await req.body();
          if (rawBody.trim().isNotEmpty) {
            final decoded = jsonDecode(rawBody);
            if (decoded is Map) {
              args = Map<String, dynamic>.from(decoded);
            }
          }
        } catch (e) {
          return res.status(HttpStatus.badRequest).json(<String, dynamic>{
            'ok': false,
            'error': 'Invalid JSON body: $e',
          });
        }

        final ctx = McpToolContext(
          principal: auth.principal,
          headers: headers,
        );
        final result = await callTool(toolName, args, context: ctx);
        final statusCode =
            result.isError ? HttpStatus.badRequest : HttpStatus.ok;
        return res.status(statusCode).json(<String, dynamic>{
          'ok': !result.isError,
          'content': result.content,
          if (result.structuredContent != null)
            'structuredContent': result.structuredContent,
        });
      });
    }

    if (oauth == null) return;

    final oauthPrefix = oauth.normalizedPrefix;

    // RFC 9728 Protected Resource Metadata
    app.get('/.well-known/oauth-protected-resource',
        (Request req, Response res) async {
      applyCors(res);
      return res.json(
        oauth.protectedResourceMetadata(
          publicUrl: resolvePublicUrl(req),
          mcpPath: basePath,
        ),
      );
    });
    app.get('/.well-known/oauth-protected-resource$basePath',
        (Request req, Response res) async {
      applyCors(res);
      return res.json(
        oauth.protectedResourceMetadata(
          publicUrl: resolvePublicUrl(req),
          mcpPath: basePath,
        ),
      );
    });

    // RFC 8414 Authorization Server Metadata
    app.get('/.well-known/oauth-authorization-server',
        (Request req, Response res) async {
      applyCors(res);
      return res.json(
        oauth.authorizationServerMetadata(
          publicUrl: resolvePublicUrl(req),
        ),
      );
    });

    // RFC 7591 Dynamic Client Registration
    app.route('OPTIONS', '$oauthPrefix/register',
        (Request req, Response res) async {
      applyCors(res);
      return res.status(HttpStatus.noContent).send('');
    });
    app.post('$oauthPrefix/register', (Request req, Response res) async {
      applyCors(res);
      try {
        final rawBody = await req.body();
        final decoded = jsonDecode(rawBody);
        if (decoded is! Map) {
          return res.status(HttpStatus.badRequest).json(<String, dynamic>{
            'error': 'invalid_client_metadata',
            'error_description': 'Request body must be a JSON object.',
          });
        }
        final created = oauth.registerClient(Map<String, dynamic>.from(decoded));
        return res.status(HttpStatus.created).json(created);
      } catch (e) {
        return res.status(HttpStatus.badRequest).json(<String, dynamic>{
          'error': 'invalid_client_metadata',
          'error_description': e.toString(),
        });
      }
    });

    // OAuth 2.1 Authorization Endpoint (GET renders login & consent page)
    app.get('$oauthPrefix/authorize', (Request req, Response res) async {
      final clientId = req.queryParam('client_id')?.trim() ?? '';
      final redirectUri = req.queryParam('redirect_uri')?.trim() ?? '';
      final responseType = req.queryParam('response_type')?.trim() ?? 'code';
      final scope = req.queryParam('scope')?.trim() ?? 'mcp:tools';
      final state = req.queryParam('state')?.trim() ?? '';
      final codeChallenge = req.queryParam('code_challenge')?.trim() ?? '';
      final codeChallengeMethod =
          req.queryParam('code_challenge_method')?.trim() ?? 'S256';

      if (responseType != 'code' || clientId.isEmpty || redirectUri.isEmpty) {
        return res.status(HttpStatus.badRequest).send(
          'Invalid OAuth request: response_type=code, client_id, and redirect_uri are required.',
        );
      }

      final client = oauth.resolveClient(clientId, redirectUri);
      if (client == null) {
        return res.status(HttpStatus.badRequest).send(
          'Unknown OAuth client or disallowed redirect_uri.',
        );
      }

      final html = oauth.renderAuthorizeHtml(
        actionPath: '$oauthPrefix/authorize',
        clientName: client.clientName,
        clientId: clientId,
        redirectUri: redirectUri,
        scope: scope,
        state: state,
        codeChallenge: codeChallenge,
        codeChallengeMethod: codeChallengeMethod,
      );
      res.raw.headers.contentType = ContentType.html;
      return res.send(html);
    });

    // OAuth 2.1 Authorization Endpoint (POST verifies credentials & redirects back)
    app.post('$oauthPrefix/authorize', (Request req, Response res) async {
      final form = await _parseFormOrJsonBody(req);
      final clientId = form['client_id'] ?? '';
      final redirectUri = form['redirect_uri'] ?? '';
      final scope = form['scope'] ?? 'mcp:tools';
      final state = form['state'] ?? '';
      final codeChallenge = form['code_challenge'] ?? '';
      final codeChallengeMethod = form['code_challenge_method'] ?? 'S256';
      final decision = (form['decision'] ?? 'allow').toLowerCase();
      final email = (form['email'] ?? '').trim();
      final password = form['password'] ?? '';

      final client = oauth.resolveClient(clientId, redirectUri);
      if (client == null) {
        return res.status(HttpStatus.badRequest).send(
          'Unknown OAuth client or disallowed redirect_uri.',
        );
      }

      if (decision == 'deny') {
        final deniedUrl = _appendQueryParams(redirectUri, <String, String>{
          'error': 'access_denied',
          if (state.isNotEmpty) 'state': state,
        });
        return res.redirect(deniedUrl);
      }

      final principal = await oauth.verifyCredentials(email, password);
      if (principal == null) {
        final html = oauth.renderAuthorizeHtml(
          actionPath: '$oauthPrefix/authorize',
          clientName: client.clientName,
          clientId: clientId,
          redirectUri: redirectUri,
          scope: scope,
          state: state,
          codeChallenge: codeChallenge,
          codeChallengeMethod: codeChallengeMethod,
          errorMessage: 'Invalid email or password. Please try again.',
          emailPrefill: email,
        );
        res.raw.headers.contentType = ContentType.html;
        return res.status(HttpStatus.unauthorized).send(html);
      }

      final scopes = scope
          .split(RegExp(r'\s+'))
          .where((s) => s.isNotEmpty)
          .toList();
      final code = oauth.createAuthorizationCode(
        clientId: clientId,
        redirectUri: redirectUri,
        principal: principal,
        scopes: scopes.isEmpty ? const <String>['mcp:tools'] : scopes,
        codeChallenge: codeChallenge.isEmpty ? null : codeChallenge,
        codeChallengeMethod: codeChallengeMethod,
      );

      final callbackUrl = _appendQueryParams(redirectUri, <String, String>{
        'code': code,
        if (state.isNotEmpty) 'state': state,
      });
      return res.redirect(callbackUrl);
    });

    // OAuth 2.1 Token Endpoint
    app.route('OPTIONS', '$oauthPrefix/token',
        (Request req, Response res) async {
      applyCors(res);
      return res.status(HttpStatus.noContent).send('');
    });
    app.post('$oauthPrefix/token', (Request req, Response res) async {
      applyCors(res);
      res.raw.headers.set('Cache-Control', 'no-store');
      res.raw.headers.set('Pragma', 'no-cache');

      final headers = extractHeaders(req);
      final params = await _parseFormOrJsonBody(req);

      var clientId = params['client_id'];
      var clientSecret = params['client_secret'];
      final rawAuth = headers['authorization']?.trim() ?? '';
      if (rawAuth.toLowerCase().startsWith('basic ')) {
        try {
          final decoded = utf8.decode(base64.decode(rawAuth.substring(6).trim()));
          final idx = decoded.indexOf(':');
          if (idx > 0) {
            clientId ??= Uri.decodeComponent(decoded.substring(0, idx));
            clientSecret ??= Uri.decodeComponent(decoded.substring(idx + 1));
          }
        } catch (_) {}
      }

      try {
        final tokens = oauth.exchangeToken(
          grantType: params['grant_type'] ?? '',
          publicUrl: resolvePublicUrl(req),
          code: params['code'],
          redirectUri: params['redirect_uri'],
          clientId: clientId,
          clientSecret: clientSecret,
          codeVerifier: params['code_verifier'],
          refreshToken: params['refresh_token'],
        );
        return res.json(tokens);
      } catch (e) {
        return res.status(HttpStatus.badRequest).json(formatOAuthError(e));
      }
    });
  }

  static Future<Map<String, String>> _parseFormOrJsonBody(Request req) async {
    final raw = await req.body();
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return <String, String>{};
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          return decoded.map(
            (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
          );
        }
      } catch (_) {}
    }
    return Uri.splitQueryString(trimmed);
  }

  static String _appendQueryParams(String baseUrl, Map<String, String> params) {
    final uri = Uri.parse(baseUrl);
    final merged = Map<String, String>.from(uri.queryParameters)..addAll(params);
    return uri.replace(queryParameters: merged).toString();
  }

  static String _normalizePath(String path) {
    var p = path.trim();
    if (p.isEmpty || p == '/') return '/mcp';
    if (!p.startsWith('/')) p = '/$p';
    if (p.endsWith('/')) p = p.substring(0, p.length - 1);
    return p;
  }
}
