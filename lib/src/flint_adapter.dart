import 'dart:convert';
import 'dart:io';

import 'package:flint_dart/flint_dart.dart';

import 'mcp_server.dart';
import 'mcp_types.dart';
import 'openapi_generator.dart';

/// Mounts an [McpServer] directly onto a [Flint] HTTP application.
extension McpFlintAdapter on McpServer {
  /// Registers both:
  /// 1. **Remote MCP Streamable HTTP**:
  ///    - `POST <path>` (JSON-RPC 2.0 MCP endpoint)
  ///    - `GET <path>` (Server metadata & health)
  ///    - `DELETE <path>` (Close MCP session)
  /// 2. **ChatGPT Custom GPT Actions (OpenAPI 3.1)**:
  ///    - `GET <path>/openapi.json` (Auto-generated OpenAPI 3.1 schema)
  ///    - `POST <path>/actions/:toolName` (REST endpoint per registered tool)
  void mountOnFlint(
    Flint app, {
    String path = '/mcp',
    String? publicUrl,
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
        'Mcp-Session-Id',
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
        return publicUrl.trim();
      }
      final headers = extractHeaders(req);
      final proto = headers['x-forwarded-proto'] ?? req.raw.uri.scheme;
      final host = headers['host'] ??
          '${req.raw.uri.host}${req.raw.uri.hasPort ? ':${req.raw.uri.port}' : ''}';
      return '$proto://$host';
    }

    // CORS preflight for MCP endpoint
    app.route('OPTIONS', basePath, (Request req, Response res) async {
      applyCors(res);
      return res.status(HttpStatus.noContent).send('');
    });

    // GET /mcp -> Server discovery / health
    app.get(basePath, (Request req, Response res) async {
      applyCors(res);
      return res.json(<String, dynamic>{
        'name': name,
        'version': version,
        if (description != null) 'description': description,
        'protocolVersion': protocolVersion,
        'transport': 'streamable-http',
        'toolsCount': tools.length,
        'resourcesCount': resources.length,
        'promptsCount': prompts.length,
        if (enableOpenApiActions) 'openapiUrl': '$basePath/openapi.json',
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
      final auth = await authenticate(headers);
      if (!auth.isAuthenticated) {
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

    if (!enableOpenApiActions) return;

    // GET /mcp/openapi.json -> ChatGPT Custom GPT Actions schema
    app.get('$basePath/openapi.json', (Request req, Response res) async {
      applyCors(res);
      final spec = McpOpenApiGenerator.generate(
        this,
        serverUrl: resolvePublicUrl(req),
        basePath: basePath,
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
      final auth = await authenticate(headers);
      if (!auth.isAuthenticated) {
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

  static String _normalizePath(String path) {
    var p = path.trim();
    if (p.isEmpty || p == '/') return '/mcp';
    if (!p.startsWith('/')) p = '/$p';
    if (p.endsWith('/')) p = p.substring(0, p.length - 1);
    return p;
  }
}
