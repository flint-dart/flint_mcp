# flint_mcp

Build **Model Context Protocol (MCP)** servers and **ChatGPT Custom GPT Actions** directly inside any **Flint Dart** application — define your tools once and expose them to **ChatGPT**, **Claude**, **Cursor**, **VS Code**, and **Antigravity**.

## Features

- **Remote MCP (Streamable HTTP, `2025-03-26`)**: Mounts `POST /mcp`, `GET /mcp`, and `DELETE /mcp` with `Mcp-Session-Id` support.
- **Auto-Generated ChatGPT Custom GPT Actions (OpenAPI 3.1)**: Automatically serves `GET /mcp/openapi.json` and `POST /mcp/actions/:toolName` with `x-openai-isConsequential` derived from tool annotations.
- **Built-in Auth**: Bearer token (`McpAuth.bearerToken`) and API key (`McpAuth.apiKey`) helpers with typed `McpPrincipal` context.
- **Tools, Resources & Prompts**: Full support for `tools/list`, `tools/call`, `resources/list`, `resources/read`, `prompts/list`, and `prompts/get`.
- **Stdio Transport**: Run the exact same `McpServer` locally via `await mcp.serveStdio()`.

## Quick Start

```dart
import 'package:flint_dart/flint_dart.dart';
import 'package:flint_mcp/flint_mcp.dart';

Future<void> main() async {
  final app = Flint();

  final mcp = McpServer(
    name: 'my-flint-app',
    version: '1.0.0',
    description: 'Control my Flint Dart app from ChatGPT.',
    authenticator: McpAuth.bearerToken((token) async {
      // Verify user API token or JWT
      return token == 'my-secret' ? const McpPrincipal(id: 'u1') : null;
    }),
  );

  mcp.tool(
    name: 'get_sales_summary',
    description: 'Get total sales for a given date range.',
    readOnly: true,
    inputSchema: McpSchema.object({
      'days': McpSchema.integer(description: 'Number of past days', minimum: 1),
    }, required: ['days']),
    handler: (ctx, args) async {
      return McpToolResult.json({
        'days': args['days'],
        'revenue': 12450.0,
      });
    },
  );

  mcp.mountOnFlint(app, path: '/mcp', publicUrl: 'https://api.example.com');
  await app.listen(port: 8080);
}
```

## Connecting to ChatGPT

### Option 1: ChatGPT MCP Connector / App
1. Deploy your Flint Dart app over HTTPS (e.g. `https://api.example.com/mcp`).
2. In ChatGPT (**Settings → Connectors / Apps → Add MCP Server**), enter:
   - **Server URL**: `https://api.example.com/mcp`
   - **Authentication**: Bearer Token / API Key (matching your `McpAuthenticator`)

### Option 2: ChatGPT Custom GPT Action (OpenAPI)
1. In ChatGPT (**Explore GPTs → Create → Configure → Actions → Create new action**):
   - Click **Import from URL** and enter `https://api.example.com/mcp/openapi.json`.
   - Under **Authentication**, choose **API Key → Bearer** and enter your token.
2. Save — ChatGPT can now call every registered tool directly.
