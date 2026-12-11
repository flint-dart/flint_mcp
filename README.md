# flint_mcp

Build **Model Context Protocol (MCP)** servers and **ChatGPT Custom GPT Actions** directly inside any **Flint Dart** application — define your tools once and expose them to **ChatGPT**, **Claude**, **Cursor**, **VS Code**, and **Antigravity**.

## Features

- **Remote MCP Streamable HTTP (`2025-06-18`, `2025-03-26`, `2024-11-05`)**: Mounts `POST /mcp`, `GET /mcp`, `DELETE /mcp`, and `OPTIONS /mcp` with automatic protocol version negotiation, `Mcp-Session-Id`, and `Mcp-Protocol-Version` headers.
- **Built-in Auth + OAuth 2.1 + PKCE**:
  - Bearer token (`McpAuth.bearerToken`) and API key (`McpAuth.apiKey`) with typed `McpPrincipal` context and per-tool `requiredScopes`.
  - Cryptographic API key helper (`McpApiKey.generate`, `McpApiKey.hash`, constant-time `McpApiKey.verifyHash`).
  - Opt-in URL path-token (`allowPathToken: true` → `/mcp/:token`) and query-token (`allowQueryToken: true` → `/mcp?token=...`) auth for clients that cannot send custom headers.
  - Full OAuth 2.1 + PKCE + Dynamic Client Registration (`McpOAuthProvider`) for ChatGPT / Claude "Sign in & Redirect Back".
- **Auto-Generated ChatGPT Custom GPT Actions (OpenAPI 3.1)**: Serves `GET /mcp/openapi.json` and `POST /mcp/actions/:toolName` with `x-openai-isConsequential` derived from tool annotations.
- **Tools, Resources, Resource Templates & Prompts**: Full support for `tools/list`, `tools/call`, `resources/list`, `resources/templates/list`, `resources/read`, `prompts/list`, and `prompts/get`.
- **Strict Validation & LLM Ergonomics**: Built-in JSON Schema argument validation, optional `cleanEmptyOptionalStrings` (with per-tool `preserveEmptyArgKeys`), dynamic per-tenant `instructionsBuilder`, and `onToolCall` audit hooks.
- **Authenticated Stdio Transport**: Run the exact same `McpServer` locally via `await mcp.serveStdio(apiKey: Platform.environment['MY_API_KEY'])`.

## Quick Start

```dart
import 'package:flint_dart/flint_dart.dart';
import 'package:flint_mcp/flint_mcp.dart';

Future<void> main() async {
  final app = Flint();

  final mcp = McpServer(
    name: 'my-flint-app',
    version: '1.0.0',
    description: 'Control my Flint Dart app from ChatGPT and MCP clients.',
    cleanEmptyOptionalStrings: true,
    instructionsBuilder: (ctx) =>
        'Connected as ${ctx.principal?.name ?? ctx.principal?.id}.',
    authenticator: McpAuth.apiKey((key) async {
      // Look up McpApiKey.hash(key) in your DB
      return const McpPrincipal(
        id: 'u1',
        name: 'Admin',
        scopes: ['sales:read'],
        metadata: {'organizationId': 'org_1'},
      );
    }),
  );

  mcp.tool(
    name: 'get_sales_summary',
    description: 'Get total sales for a given date range.',
    readOnly: true,
    requiredScopes: ['sales:read'],
    inputSchema: McpSchema.object({
      'days': McpSchema.integer(description: 'Number of past days', minimum: 1),
    }, required: ['days']),
    handler: (ctx, args) async {
      return McpToolResult.json({
        'orgId': ctx.principal?.metadata['organizationId'],
        'days': args['days'],
        'revenue': 12450.0,
      });
    },
  );

  mcp.resourceTemplate(
    uriTemplate: 'app://orders/{orderId}',
    name: 'Order Detail',
    reader: (ctx, params) => '{"orderId":"${params['orderId']}"}',
  );

  mcp.mountOnFlint(
    app,
    path: '/mcp',
    publicUrl: 'https://api.example.com',
    allowPathToken: true,
    allowQueryToken: true,
  );
  await app.listen(port: 8080);
}
```

## Connecting to ChatGPT & MCP Clients

### Option 1: Remote MCP Server (ChatGPT, Claude, Cursor, Antigravity)
1. Deploy your Flint Dart app over HTTPS (e.g. `https://api.example.com/mcp`).
2. Connect using:
   - **OAuth 2.1**: Pass `oauth: McpOAuthProvider(...)` to `mountOnFlint(...)`.
   - **Bearer / API Key Header**: `Authorization: Bearer <key>` or `X-API-Key: <key>`.
   - **URL Token (optional)**: Enable `allowPathToken: true` and use `https://api.example.com/mcp/<key>`.

OAuth authorization pages use the package's built-in HTML by default. To render
the page with Flint UI, register a Flint page component in your app and set
`authorizePageComponent` on `McpOAuthProvider` to that component's registry key.
The page receives `actionPath`, `clientName`, `clientId`, `redirectUri`,
`scope`, `state`, `codeChallenge`, and `codeChallengeMethod` props. After a
failed sign-in it also receives `errorMessage` and `emailPrefill`. It should
submit the OAuth values with the user's credentials to `actionPath` using a
standard HTML form.

### Option 2: ChatGPT Custom GPT Action (OpenAPI)
1. In ChatGPT (**Explore GPTs → Create → Configure → Actions → Create new action**):
   - Click **Import from URL** and enter `https://api.example.com/mcp/openapi.json`.
   - Under **Authentication**, choose **API Key → Bearer** or **OAuth**.
2. Save — ChatGPT can now call every registered tool directly.
