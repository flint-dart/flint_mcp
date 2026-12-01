# Changelog

## 0.1.0 - 2026-12-01

- Initial release of `flint_mcp`.
- Added MCP `2025-03-26` JSON-RPC 2.0 server (`McpServer`) with tools, resources, prompts, batch requests, and `McpSchema` builder.
- Added `McpAuth.bearerToken` and `McpAuth.apiKey` authentication helpers.
- Added `McpFlintAdapter.mountOnFlint` for Streamable HTTP (`/mcp`) and auto-generated OpenAPI 3.1 ChatGPT Custom GPT Actions (`/mcp/openapi.json` & `/mcp/actions/:toolName`).
- Added `McpStdioTransport.serveStdio` for local CLI/desktop MCP clients.
