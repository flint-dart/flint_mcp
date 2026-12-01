import 'dart:convert';
import 'dart:io';

import 'package:flint_dart/flint_dart.dart';
import 'package:flint_mcp/flint_mcp.dart';
import 'package:test/test.dart';

McpServer _createTestServer({McpAuthenticator? authenticator}) {
  final mcp = McpServer(
    name: 'test-flint-mcp',
    version: '1.0.0',
    description: 'Test MCP server for Flint Dart',
    authenticator: authenticator,
  );

  mcp.tool(
    name: 'add_numbers',
    title: 'Add Numbers',
    description: 'Adds two integers together.',
    readOnly: true,
    inputSchema: McpSchema.object(
      {
        'a': McpSchema.integer(description: 'First number'),
        'b': McpSchema.integer(description: 'Second number'),
      },
      required: ['a', 'b'],
    ),
    handler: (ctx, args) {
      final a = args['a'] as int;
      final b = args['b'] as int;
      return McpToolResult.json({
        'sum': a + b,
        'caller': ctx.principal?.id ?? 'none',
      });
    },
  );

  mcp.tool(
    name: 'delete_item',
    description: 'Deletes an item permanently.',
    destructive: true,
    inputSchema: McpSchema.object(
      {'id': McpSchema.string(description: 'Item ID')},
      required: ['id'],
    ),
    handler: (ctx, args) => McpToolResult.text('Deleted ${args['id']}'),
  );

  mcp.resource(
    uri: 'flint://health',
    name: 'Health',
    mimeType: 'application/json',
    reader: (_) => '{"ok":true}',
  );

  mcp.prompt(
    name: 'deploy_checklist',
    description: 'Generates a deployment checklist',
    arguments: const [McpPromptArgument(name: 'domain', required: true)],
    builder: (_, args) => [
      {
        'role': 'user',
        'content': {
          'type': 'text',
          'text': 'Prepare deployment checklist for ${args['domain']}',
        },
      },
    ],
  );

  return mcp;
}

void main() {
  group('McpServer JSON-RPC protocol', () {
    test('handles initialize, ping, and notifications/initialized', () async {
      final mcp = _createTestServer();

      final init = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': {'protocolVersion': '2025-03-26'},
      }) as Map<String, dynamic>;

      expect(init['result']['protocolVersion'], '2025-03-26');
      expect(init['result']['serverInfo']['name'], 'test-flint-mcp');
      expect(init['result']['capabilities']['tools'], isNotNull);
      expect(init['result']['capabilities']['resources'], isNotNull);
      expect(init['result']['capabilities']['prompts'], isNotNull);

      final notif = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      });
      expect(notif, isNull);

      final ping = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'ping',
      }) as Map<String, dynamic>;
      expect(ping['result'], isEmpty);
    });

    test('lists and calls tools with validation and structured output',
        () async {
      final mcp = _createTestServer();

      final list = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/list',
      }) as Map<String, dynamic>;
      final tools = list['result']['tools'] as List;
      expect(tools.length, 2);

      final call = await mcp.handleJsonRpc(
        {
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'tools/call',
          'params': {
            'name': 'add_numbers',
            'arguments': {'a': 10, 'b': 32},
          },
        },
        context: const McpToolContext(principal: McpPrincipal(id: 'u42')),
      ) as Map<String, dynamic>;

      expect(call['result']['structuredContent']['sum'], 42);
      expect(call['result']['structuredContent']['caller'], 'u42');

      final missingArg = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 3,
        'method': 'tools/call',
        'params': {
          'name': 'add_numbers',
          'arguments': {'a': 10},
        },
      }) as Map<String, dynamic>;
      expect(missingArg['result']['isError'], isTrue);
    });

    test('lists and reads resources and prompts', () async {
      final mcp = _createTestServer();

      final resRead = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'resources/read',
        'params': {'uri': 'flint://health'},
      }) as Map<String, dynamic>;
      expect(resRead['result']['contents'][0]['text'], '{"ok":true}');

      final promptGet = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'prompts/get',
        'params': {
          'name': 'deploy_checklist',
          'arguments': {'domain': 'appstore.eulogia.net'},
        },
      }) as Map<String, dynamic>;
      expect(
        promptGet['result']['messages'][0]['content']['text'],
        contains('appstore.eulogia.net'),
      );
    });
  });

  group('OpenAPI 3.1 generator', () {
    test('generates ChatGPT Custom GPT Action paths and annotations', () {
      final mcp = _createTestServer(
        authenticator: McpAuth.bearerToken(
          (t) => t == 'ok' ? const McpPrincipal(id: 'u1') : null,
        ),
      );
      final spec = McpOpenApiGenerator.generate(
        mcp,
        serverUrl: 'https://api.eulogia.net',
      );

      expect(spec['openapi'], '3.1.0');
      expect(spec['servers'][0]['url'], 'https://api.eulogia.net');
      expect(
        spec['paths']['/mcp/actions/add_numbers']['post']
            ['x-openai-isConsequential'],
        isFalse,
      );
      expect(
        spec['paths']['/mcp/actions/delete_item']['post']
            ['x-openai-isConsequential'],
        isTrue,
      );
      expect(spec['components']['securitySchemes']['BearerAuth'], isNotNull);
    });
  });

  group('Flint HTTP integration (mountOnFlint)', () {
    late HttpServer server;
    late int port;
    final client = HttpClient();

    setUpAll(() async {
      final app = Flint(withDefaultMiddleware: false);
      final mcp = _createTestServer(
        authenticator: McpAuth.bearerToken(
          (t) => t == 'secret-123' ? const McpPrincipal(id: 'dev_1') : null,
        ),
      );
      mcp.mountOnFlint(app, path: '/mcp');

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((req) => app.handleRequest(req));
    });

    tearDownAll(() async {
      client.close(force: true);
      await server.close(force: true);
    });

    test('rejects unauthenticated POST /mcp and accepts valid Bearer token',
        () async {
      final unauthReq = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/mcp'),
      );
      unauthReq.headers.contentType = ContentType.json;
      unauthReq.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}));
      final unauthRes = await unauthReq.close();
      expect(unauthRes.statusCode, HttpStatus.unauthorized);
      await unauthRes.drain<void>();

      final authReq = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/mcp'),
      );
      authReq.headers.contentType = ContentType.json;
      authReq.headers.set('Authorization', 'Bearer secret-123');
      authReq.write(jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': {},
      }));
      final authRes = await authReq.close();
      expect(authRes.statusCode, HttpStatus.ok);
      expect(authRes.headers.value('mcp-session-id'), isNotEmpty);
      final body = jsonDecode(await utf8.decoder.bind(authRes).join())
          as Map<String, dynamic>;
      expect(body['result']['serverInfo']['name'], 'test-flint-mcp');
    });

    test('serves /mcp/openapi.json and executes /mcp/actions/:toolName',
        () async {
      final specReq = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/mcp/openapi.json'),
      );
      final specRes = await specReq.close();
      expect(specRes.statusCode, HttpStatus.ok);
      final spec = jsonDecode(await utf8.decoder.bind(specRes).join())
          as Map<String, dynamic>;
      expect(spec['openapi'], '3.1.0');
      expect(spec['paths']['/mcp/actions/add_numbers'], isNotNull);

      final actionReq = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/mcp/actions/add_numbers'),
      );
      actionReq.headers.contentType = ContentType.json;
      actionReq.headers.set('Authorization', 'Bearer secret-123');
      actionReq.write(jsonEncode({'a': 7, 'b': 8}));
      final actionRes = await actionReq.close();
      expect(actionRes.statusCode, HttpStatus.ok);
      final actionBody = jsonDecode(await utf8.decoder.bind(actionRes).join())
          as Map<String, dynamic>;
      expect(actionBody['ok'], isTrue);
      expect(actionBody['structuredContent']['sum'], 15);
      expect(actionBody['structuredContent']['caller'], 'dev_1');
    });
  });

  group('OAuth 2.1 + PKCE end-to-end flow', () {
    late HttpServer server;
    late int port;
    final client = HttpClient();

    setUpAll(() async {
      final app = Flint(withDefaultMiddleware: false);
      final mcp = _createTestServer();
      final oauth = McpOAuthProvider(
        appName: 'Test Flint App',
        signingSecret: 'super-secret-oauth-signing-key-2026',
        verifyCredentials: (email, password) {
          if (email == 'admin@eulogia.net' && password == 'pass123') {
            return const McpPrincipal(
              id: 'user_99',
              email: 'admin@eulogia.net',
              name: 'Ademola',
              scopes: ['mcp:tools'],
            );
          }
          return null;
        },
      );
      mcp.mountOnFlint(app, path: '/mcp', oauth: oauth);

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((req) => app.handleRequest(req));
    });

    tearDownAll(() async {
      client.close(force: true);
      await server.close(force: true);
    });

    test('completes full discovery, DCR, login, PKCE token exchange, and MCP call',
        () async {
      final base = 'http://127.0.0.1:$port';

      // 1. Unauthenticated /mcp returns 401 + RFC 9728 WWW-Authenticate header
      final unauthReq = await client.postUrl(Uri.parse('$base/mcp'));
      unauthReq.headers.contentType = ContentType.json;
      unauthReq.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}));
      final unauthRes = await unauthReq.close();
      expect(unauthRes.statusCode, HttpStatus.unauthorized);
      expect(
        unauthRes.headers.value('www-authenticate'),
        contains('/.well-known/oauth-protected-resource'),
      );
      await unauthRes.drain<void>();

      // 2. Discovery metadata endpoints
      final metaReq = await client
          .getUrl(Uri.parse('$base/.well-known/oauth-authorization-server'));
      final metaRes = await metaReq.close();
      expect(metaRes.statusCode, HttpStatus.ok);
      final meta = jsonDecode(await utf8.decoder.bind(metaRes).join())
          as Map<String, dynamic>;
      expect(meta['authorization_endpoint'], '$base/oauth/authorize');
      expect(meta['token_endpoint'], '$base/oauth/token');
      expect(meta['registration_endpoint'], '$base/oauth/register');

      // 3. Dynamic Client Registration
      final regReq = await client.postUrl(Uri.parse('$base/oauth/register'));
      regReq.headers.contentType = ContentType.json;
      regReq.write(jsonEncode({
        'client_name': 'ChatGPT',
        'redirect_uris': ['https://chatgpt.com/connector_platform_oauth_redirect'],
      }));
      final regRes = await regReq.close();
      expect(regRes.statusCode, HttpStatus.created);
      final reg = jsonDecode(await utf8.decoder.bind(regRes).join())
          as Map<String, dynamic>;
      final clientId = reg['client_id'] as String;
      expect(clientId, startsWith('flint_'));

      // 4. GET /oauth/authorize renders login page
      const verifier = 'my-super-long-pkce-code-verifier-string-1234567890';
      final challenge = McpOAuthProvider.computeS256Challenge(verifier);
      const redirectUri =
          'https://chatgpt.com/connector_platform_oauth_redirect';
      final getAuthReq = await client.getUrl(
        Uri.parse(
          '$base/oauth/authorize?response_type=code&client_id=$clientId'
          '&redirect_uri=${Uri.encodeQueryComponent(redirectUri)}'
          '&state=xyz987&code_challenge=$challenge&code_challenge_method=S256',
        ),
      );
      final getAuthRes = await getAuthReq.close();
      expect(getAuthRes.statusCode, HttpStatus.ok);
      final html = await utf8.decoder.bind(getAuthRes).join();
      expect(html, contains('Sign in to Test Flint App'));

      // 5. POST /oauth/authorize logs user in and redirects back with code + state
      final postAuthReq = await client.postUrl(Uri.parse('$base/oauth/authorize'));
      postAuthReq.followRedirects = false;
      postAuthReq.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded');
      postAuthReq.write(Uri(queryParameters: {
        'client_id': clientId,
        'redirect_uri': redirectUri,
        'scope': 'mcp:tools',
        'state': 'xyz987',
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
        'email': 'admin@eulogia.net',
        'password': 'pass123',
        'decision': 'allow',
      }).query);
      final postAuthRes = await postAuthReq.close();
      expect(postAuthRes.statusCode, HttpStatus.movedTemporarily);
      final location = postAuthRes.headers.value(HttpHeaders.locationHeader)!;
      await postAuthRes.drain<void>();
      final cbUri = Uri.parse(location);
      expect(cbUri.host, 'chatgpt.com');
      expect(cbUri.queryParameters['state'], 'xyz987');
      final code = cbUri.queryParameters['code']!;
      expect(code, isNotEmpty);

      // 6. POST /oauth/token exchanges code + PKCE verifier for access_token
      final tokReq = await client.postUrl(Uri.parse('$base/oauth/token'));
      tokReq.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded');
      tokReq.write(Uri(queryParameters: {
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': redirectUri,
        'client_id': clientId,
        'code_verifier': verifier,
      }).query);
      final tokRes = await tokReq.close();
      expect(tokRes.statusCode, HttpStatus.ok);
      final tok = jsonDecode(await utf8.decoder.bind(tokRes).join())
          as Map<String, dynamic>;
      final accessToken = tok['access_token'] as String;
      expect(accessToken, isNotEmpty);
      expect(tok['token_type'], 'Bearer');
      expect(tok['refresh_token'], isNotEmpty);

      // 7. Call POST /mcp with the OAuth access_token
      final mcpReq = await client.postUrl(Uri.parse('$base/mcp'));
      mcpReq.headers.contentType = ContentType.json;
      mcpReq.headers.set('Authorization', 'Bearer $accessToken');
      mcpReq.write(jsonEncode({
        'jsonrpc': '2.0',
        'id': 9,
        'method': 'tools/call',
        'params': {
          'name': 'add_numbers',
          'arguments': {'a': 20, 'b': 22},
        },
      }));
      final mcpRes = await mcpReq.close();
      expect(mcpRes.statusCode, HttpStatus.ok);
      final mcpBody = jsonDecode(await utf8.decoder.bind(mcpRes).join())
          as Map<String, dynamic>;
      expect(mcpBody['result']['structuredContent']['sum'], 42);
      expect(mcpBody['result']['structuredContent']['caller'], 'user_99');
    });
  });
}
