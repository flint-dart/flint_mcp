# Changelog

## 0.2.0 - 2026-12-01

- Added built-in **OAuth 2.1 + PKCE (`McpOAuthProvider`)** so ChatGPT users can click **Connect**, sign in on your Flint Dart app, and redirect straight back to ChatGPT without copying API keys.
- Added RFC 9728 Protected Resource Metadata (`/.well-known/oauth-protected-resource`), RFC 8414 Authorization Server Metadata (`/.well-known/oauth-authorization-server`), RFC 7591 Dynamic Client Registration (`/oauth/register`), PKCE `S256` `/oauth/authorize` + `/oauth/token`, and `WWW-Authenticate` challenge headers.
- Updated `McpOpenApiGenerator` to emit OAuth2 `authorizationCode` security schemes when `oauth` is configured.

## 0.1.0 - 2026-12-01

- Initial release of `flint_mcp`.
- Added MCP `2025-03-26` JSON-RPC 2.0 server (`McpServer`) with tools, resources, prompts, batch requests, and `McpSchema` builder.
- Added `McpAuth.bearerToken` and `McpAuth.apiKey` authentication helpers.
- Added `McpFlintAdapter.mountOnFlint` for Streamable HTTP (`/mcp`) and auto-generated OpenAPI 3.1 ChatGPT Custom GPT Actions (`/mcp/openapi.json` & `/mcp/actions/:toolName`).
- Added `McpStdioTransport.serveStdio` for local CLI/desktop MCP clients.
