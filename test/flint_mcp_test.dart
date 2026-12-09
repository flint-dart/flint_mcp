import 'dart:async';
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

  group('MCP 2025-06-18 standard features & ergonomics', () {
    test('negotiates protocolVersion and builds dynamic per-tenant instructions',
        () async {
      final mcp = McpServer(
        name: 'pulsehr-mcp',
        version: '1.1.0',
        instructionsBuilder: (ctx) {
          final org = ctx.principal?.metadata['org'] ?? 'Default';
          return 'Connected to $org as ${ctx.principal?.name ?? 'Guest'}';
        },
      );

      const ctx = McpToolContext(
        principal: McpPrincipal(
          id: 'admin_1',
          name: 'Ademola',
          metadata: {'org': 'Eulogia'},
        ),
      );

      final initLatest = await mcp.handleJsonRpc(
        {
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'initialize',
          'params': {'protocolVersion': '2025-06-18'},
        },
        context: ctx,
      ) as Map<String, dynamic>;
      expect(initLatest['result']['protocolVersion'], '2025-06-18');
      expect(
        initLatest['result']['instructions'],
        'Connected to Eulogia as Ademola',
      );

      final initLegacy = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'initialize',
        'params': {'protocolVersion': '2024-11-05'},
      }) as Map<String, dynamic>;
      expect(initLegacy['result']['protocolVersion'], '2024-11-05');

      final initUnknown = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 3,
        'method': 'initialize',
        'params': {'protocolVersion': '2099-01-01'},
      }) as Map<String, dynamic>;
      expect(initUnknown['result']['protocolVersion'], '2025-03-26');
    });

    test('supports resource templates (resources/templates/list & dynamic read)',
        () async {
      final mcp = McpServer(name: 'tpl-mcp', version: '1.0.0');
      mcp.resourceTemplate(
        uriTemplate: 'pulsehr://tasks/{taskId}',
        name: 'Task Detail',
        description: 'Reads a single task by ID',
        reader: (ctx, params) => jsonEncode({
          'taskId': params['taskId'],
          'caller': ctx.principal?.id,
        }),
      );

      final listRes = await mcp.handleJsonRpc({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'resources/templates/list',
      }) as Map<String, dynamic>;
      final templates = listRes['result']['resourceTemplates'] as List;
      expect(templates.length, 1);
      expect(templates.first['uriTemplate'], 'pulsehr://tasks/{taskId}');

      final readRes = await mcp.handleJsonRpc(
        {
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'resources/read',
          'params': {'uri': 'pulsehr://tasks/task%2042'},
        },
        context: const McpToolContext(principal: McpPrincipal(id: 'u7')),
      ) as Map<String, dynamic>;
      final decoded = jsonDecode(
        readRes['result']['contents'][0]['text'] as String,
      ) as Map<String, dynamic>;
      expect(decoded['taskId'], 'task 42');
      expect(decoded['caller'], 'u7');
    });

    test('validates JSON Schema types/ranges, cleans empty optional strings, enforces scopes, and emits audit events',
        () async {
      final events = <McpToolCallEvent>[];
      final mcp = McpServer(
        name: 'strict-mcp',
        version: '1.0.0',
        cleanEmptyOptionalStrings: true,
        onToolCall: events.add,
      );

      mcp.tool(
        name: 'update_task',
        description: 'Updates a task.',
        requiredScopes: ['tasks:write'],
        preserveEmptyArgKeys: ['dueDate'],
        inputSchema: McpSchema.object(
          {
            'taskId': McpSchema.string(minLength: 2),
            'priority': McpSchema.string(enumValues: ['LOW', 'HIGH']),
            'hours': McpSchema.number(minimum: 0.5, maximum: 40),
            'dueDate': McpSchema.string(),
          },
          required: ['taskId'],
        ),
        handler: (ctx, args) => McpToolResult.json(args),
      );

      // Missing scope
      final forbidden = await mcp.callTool(
        'update_task',
        {'taskId': 't1'},
        context: const McpToolContext(
          principal: McpPrincipal(id: 'u1', scopes: ['tasks:read']),
        ),
      );
      expect(forbidden.isError, isTrue);
      expect(forbidden.content.first['text'], contains('tasks:write'));

      const adminCtx = McpToolContext(
        principal: McpPrincipal(id: 'u1', scopes: ['tasks:write']),
      );

      // Invalid enum & range
      final badEnum = await mcp.callTool(
        'update_task',
        {'taskId': 't1', 'priority': 'CRITICAL'},
        context: adminCtx,
      );
      expect(badEnum.isError, isTrue);

      final badRange = await mcp.callTool(
        'update_task',
        {'taskId': 't1', 'hours': 99.5},
        context: adminCtx,
      );
      expect(badRange.isError, isTrue);

      // Strips empty optional `priority` while preserving `dueDate: ""`
      final ok = await mcp.callTool(
        'update_task',
        {'taskId': 't1', 'priority': '   ', 'dueDate': '', 'hours': 4.5},
        context: adminCtx,
      );
      expect(ok.isError, isFalse);
      expect(ok.structuredContent!.containsKey('priority'), isFalse);
      expect(ok.structuredContent!['dueDate'], '');
      expect(ok.structuredContent!['hours'], 4.5);
      expect(events.length, 1);
      expect(events.first.toolName, 'update_task');
    });

    test('generates and verifies SHA-256 prefixed API keys', () {
      final pair = McpApiKey.generate(prefix: 'phr_live');
      expect(pair.rawKey, startsWith('phr_live_'));
      expect(pair.keyPrefix, pair.rawKey.substring(0, 14));
      expect(pair.keyHash.length, 64);
      expect(McpApiKey.verifyHash(pair.rawKey, pair.keyHash), isTrue);
      expect(McpApiKey.verifyHash('${pair.rawKey}x', pair.keyHash), isFalse);
    });

    test('supports path-token, query-token, Mcp-Protocol-Version header, and 401 RPC id without breaking OpenAPI routes',
        () async {
      final keyPair = McpApiKey.generate(prefix: 'phr_live');
      final app = Flint(withDefaultMiddleware: false);
      final mcp = _createTestServer(
        authenticator: McpAuth.apiKey((key) {
          if (McpApiKey.verifyHash(key, keyPair.keyHash)) {
            return const McpPrincipal(id: 'org_admin');
          }
          return null;
        }),
      );
      mcp.mountOnFlint(
        app,
        path: '/mcp',
        allowPathToken: true,
        allowQueryToken: true,
      );

      final httpServer =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = httpServer.port;
      httpServer.listen((req) => app.handleRequest(req));
      final httpClient = HttpClient();

      try {
        // 1. 401 preserves JSON-RPC id
        final unauthReq =
            await httpClient.postUrl(Uri.parse('http://127.0.0.1:$port/mcp'));
        unauthReq.headers.contentType = ContentType.json;
        unauthReq.write(
          jsonEncode({'jsonrpc': '2.0', 'id': 'req-401', 'method': 'ping'}),
        );
        final unauthRes = await unauthReq.close();
        expect(unauthRes.statusCode, HttpStatus.unauthorized);
        final unauthBody = jsonDecode(await utf8.decoder.bind(unauthRes).join())
            as Map<String, dynamic>;
        expect(unauthBody['id'], 'req-401');

        // 2. Path token auth: POST /mcp/<token>
        final pathReq = await httpClient.postUrl(
          Uri.parse('http://127.0.0.1:$port/mcp/${keyPair.rawKey}'),
        );
        pathReq.headers.contentType = ContentType.json;
        pathReq.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 11,
            'method': 'initialize',
            'params': {'protocolVersion': '2025-06-18'},
          }),
        );
        final pathRes = await pathReq.close();
        expect(pathRes.statusCode, HttpStatus.ok);
        expect(pathRes.headers.value('mcp-protocol-version'), '2025-06-18');
        final pathBody = jsonDecode(await utf8.decoder.bind(pathRes).join())
            as Map<String, dynamic>;
        expect(pathBody['result']['protocolVersion'], '2025-06-18');

        // 3. Query token auth: POST /mcp?token=<token>
        final queryReq = await httpClient.postUrl(
          Uri.parse('http://127.0.0.1:$port/mcp?token=${keyPair.rawKey}'),
        );
        queryReq.headers.contentType = ContentType.json;
        queryReq.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 12,
            'method': 'tools/call',
            'params': {
              'name': 'add_numbers',
              'arguments': {'a': 3, 'b': 4},
            },
          }),
        );
        final queryRes = await queryReq.close();
        expect(queryRes.statusCode, HttpStatus.ok);
        final queryBody = jsonDecode(await utf8.decoder.bind(queryRes).join())
            as Map<String, dynamic>;
        expect(queryBody['result']['structuredContent']['caller'], 'org_admin');

        // 4. Static /mcp/openapi.json still resolves cleanly with allowPathToken=true
        final specReq = await httpClient.getUrl(
          Uri.parse('http://127.0.0.1:$port/mcp/openapi.json'),
        );
        final specRes = await specReq.close();
        expect(specRes.statusCode, HttpStatus.ok);
        final specBody = jsonDecode(await utf8.decoder.bind(specRes).join())
            as Map<String, dynamic>;
        expect(specBody['openapi'], '3.1.0');

        // 5. Discovery GET /mcp includes supportedProtocolVersions and tools
        final getReq =
            await httpClient.getUrl(Uri.parse('http://127.0.0.1:$port/mcp'));
        final getRes = await getReq.close();
        expect(getRes.statusCode, HttpStatus.ok);
        final getBody = jsonDecode(await utf8.decoder.bind(getRes).join())
            as Map<String, dynamic>;
        expect(getBody['supportedProtocolVersions'], contains('2025-06-18'));
        expect((getBody['tools'] as List).length, 2);
      } finally {
        httpClient.close(force: true);
        await httpServer.close(force: true);
      }
    });

    test('authenticates stdio transport via apiKey and rejects invalid keys',
        () async {
      final mcp = _createTestServer(
        authenticator: McpAuth.apiKey(
          (k) => k == 'stdio-key-1' ? const McpPrincipal(id: 'stdio_user') : null,
        ),
      );

      // Invalid key fails fast
      await expectLater(
        mcp.serveStdio(
          input: const Stream<List<int>>.empty(),
          apiKey: 'wrong-key',
        ),
        throwsA(isA<McpStdioAuthException>()),
      );

      // Valid key injects principal into tool calls
      final inputController = StreamController<List<int>>();
      final outLines = <String>[];
      final outController = StreamController<List<int>>();
      outController.stream.transform(utf8.decoder).listen(outLines.add);
      final sink = IOSink(outController.sink);

      final serveFuture = mcp.serveStdio(
        input: inputController.stream,
        output: sink,
        apiKey: 'stdio-key-1',
      );

      inputController.add(
        utf8.encode(
          '${jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': {
              'name': 'add_numbers',
              'arguments': {'a': 5, 'b': 6},
            },
          })}\n',
        ),
      );
      await inputController.close();
      await serveFuture;
      await sink.close();

      final decoded = jsonDecode(outLines.join().trim()) as Map<String, dynamic>;
      expect(decoded['result']['structuredContent']['sum'], 11);
      expect(decoded['result']['structuredContent']['caller'], 'stdio_user');
    });
  });
}
