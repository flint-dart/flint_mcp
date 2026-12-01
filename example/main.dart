import 'package:flint_dart/flint_dart.dart';
import 'package:flint_mcp/flint_mcp.dart';

Future<void> main() async {
  final app = Flint(withDefaultMiddleware: false);

  final mcp = McpServer(
    name: 'eucloudhost-mcp',
    version: '1.0.0',
    description: 'Manage domains and hosting apps from ChatGPT and MCP clients.',
    authenticator: McpAuth.bearerToken((token) async {
      if (token == 'demo-secret-key') {
        return const McpPrincipal(
          id: 'user_1',
          email: 'admin@eulogia.net',
          name: 'Ademola',
          scopes: ['domains:read', 'domains:write'],
        );
      }
      return null;
    }),
  );

  mcp.tool(
    name: 'list_domains',
    title: 'List Hosted Domains',
    description: 'Returns all domains hosted in the authenticated user account.',
    readOnly: true,
    handler: (ctx, args) async {
      return McpToolResult.json({
        'owner': ctx.principal?.email,
        'domains': ['eulogia.net', 'appstore.eulogia.net', 'eucloudhost.com'],
      });
    },
  );

  mcp.tool(
    name: 'restart_app',
    title: 'Restart Flint App',
    description: 'Restarts a deployed Flint Dart application by domain name.',
    destructive: false,
    idempotent: true,
    inputSchema: McpSchema.object(
      {
        'domain': McpSchema.string(
          description: 'Domain name of the application to restart',
        ),
      },
      required: ['domain'],
    ),
    handler: (ctx, args) async {
      final domain = args['domain'] as String;
      return McpToolResult.json({
        'domain': domain,
        'status': 'restarted',
      }, summary: 'Restarted $domain successfully.');
    },
  );

  mcp.resource(
    uri: 'flint://status',
    name: 'Server Status',
    description: 'Current server health summary',
    mimeType: 'application/json',
    reader: (ctx) => '{"healthy":true,"runtime":"flint_dart"}',
  );

  mcp.mountOnFlint(app, path: '/mcp', publicUrl: 'http://localhost:8085');

  await app.listen(port: 8085);
}
