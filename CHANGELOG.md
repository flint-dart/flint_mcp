# Changelog

## 0.3.1 - 2026-12-11

- Fixed OAuth 2.1 authorization pages being served as plain text by explicitly returning HTML responses for the sign-in page and invalid-credentials retry page.
- Added optional `authorizePageComponent` support so Flint apps can render OAuth authorization and consent through their registered Flint UI page; the built-in HTML page remains the default.

## 0.3.0 - 2026-12-09

- Added **MCP protocol version negotiation** (`2025-06-18`, `2025-03-26`, `2024-11-05`) with `Mcp-Protocol-Version` response/CORS headers.
- Added **dynamic per-tenant `instructionsBuilder`** on `McpServer` for `initialize` responses.
- Added **Resource Templates** (`mcp.resourceTemplate(...)`, `resources/templates/list`, and template-aware `resources/read`).
- Added **JSON Schema argument validation** (`type`, `enum`, `minimum`/`maximum`, `minLength`/`maxLength`, `minItems`/`maxItems`, `additionalProperties`), optional **`cleanEmptyOptionalStrings`** with per-tool `preserveEmptyArgKeys` (`McpArgs.clean`), **per-tool `requiredScopes`**, and **`onToolCall` audit observer**.
- Added **`McpApiKey`** helper (`generate`, `hash`, constant-time `verifyHash`) for SHA-256 prefixed API keys.
- Added opt-in **URL path-token (`allowPathToken`)** and **query-token (`allowQueryToken`)** auth in `mountOnFlint`, JSON-RPC `id` preservation on `401` responses, and expanded `GET /mcp` discovery metadata.
- Added **authenticated `serveStdio`** (`principal`, `apiKey`, `bearerToken`, `McpStdioAuthException`) for local CLI/desktop clients.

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
