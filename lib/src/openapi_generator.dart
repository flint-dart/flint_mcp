import 'mcp_oauth.dart';
import 'mcp_server.dart';

/// Generates a ChatGPT Custom GPT Actions-compatible OpenAPI 3.1.0 schema
/// directly from the tools registered on an [McpServer].
class McpOpenApiGenerator {
  McpOpenApiGenerator._();

  static Map<String, dynamic> generate(
    McpServer server, {
    required String serverUrl,
    String basePath = '/mcp',
    bool includeBearerAuth = true,
    McpOAuthProvider? oauth,
  }) {
    final normalizedBase = _normalizeBasePath(basePath);
    final normalizedUrl = serverUrl.endsWith('/')
        ? serverUrl.substring(0, serverUrl.length - 1)
        : serverUrl;

    final paths = <String, dynamic>{};
    for (final tool in server.tools) {
      final isReadOnly = tool.annotations?.readOnlyHint ?? false;
      final isDestructive = tool.annotations?.destructiveHint ?? false;
      final isConsequential = isDestructive || !isReadOnly;

      paths['$normalizedBase/actions/${tool.name}'] = <String, dynamic>{
        'post': <String, dynamic>{
          'operationId': _toOperationId(tool.name),
          'summary': tool.annotations?.title ?? tool.name,
          'description': tool.description,
          'x-openai-isConsequential': isConsequential,
          'requestBody': <String, dynamic>{
            'required': false,
            'content': <String, dynamic>{
              'application/json': <String, dynamic>{
                'schema': tool.inputSchema,
              },
            },
          },
          'responses': <String, dynamic>{
            '200': <String, dynamic>{
              'description': 'Successful tool execution',
              'content': <String, dynamic>{
                'application/json': <String, dynamic>{
                  'schema': <String, dynamic>{
                    'type': 'object',
                    'properties': <String, dynamic>{
                      'ok': <String, dynamic>{'type': 'boolean'},
                      'content': <String, dynamic>{
                        'type': 'array',
                        'items': <String, dynamic>{'type': 'object'},
                      },
                      'structuredContent': <String, dynamic>{'type': 'object'},
                    },
                  },
                },
              },
            },
            '401': <String, dynamic>{
              'description': 'Authentication required or invalid credentials',
            },
          },
        },
      };
    }

    final useBearer = includeBearerAuth && server.authenticator != null;
    final securitySchemes = <String, dynamic>{};
    final security = <Map<String, dynamic>>[];

    if (oauth != null) {
      final prefix = oauth.normalizedPrefix;
      securitySchemes['OAuth2'] = <String, dynamic>{
        'type': 'oauth2',
        'flows': <String, dynamic>{
          'authorizationCode': <String, dynamic>{
            'authorizationUrl': '$normalizedUrl$prefix/authorize',
            'tokenUrl': '$normalizedUrl$prefix/token',
            'scopes': <String, String>{
              for (final s in oauth.scopesSupported) s: 'Access $s',
            },
          },
        },
      };
      security.add(<String, dynamic>{'OAuth2': oauth.scopesSupported});
    }

    if (useBearer) {
      securitySchemes['BearerAuth'] = <String, dynamic>{
        'type': 'http',
        'scheme': 'bearer',
      };
      security.add(<String, dynamic>{'BearerAuth': <String>[]});
    }

    return <String, dynamic>{
      'openapi': '3.1.0',
      'info': <String, dynamic>{
        'title': server.name,
        'version': server.version,
        if (server.description != null) 'description': server.description,
      },
      'servers': <Map<String, dynamic>>[
        <String, dynamic>{'url': normalizedUrl},
      ],
      if (securitySchemes.isNotEmpty)
        'components': <String, dynamic>{
          'securitySchemes': securitySchemes,
        },
      if (security.isNotEmpty) 'security': security,
      'paths': paths,
    };
  }

  static String _normalizeBasePath(String path) {
    var p = path.trim();
    if (p.isEmpty || p == '/') return '';
    if (!p.startsWith('/')) p = '/$p';
    if (p.endsWith('/')) p = p.substring(0, p.length - 1);
    return p;
  }

  static String _toOperationId(String toolName) {
    final cleaned = toolName.replaceAll(RegExp(r'[^a-zA-Z0-9_]'), '_');
    return cleaned.isEmpty ? 'executeTool' : cleaned;
  }
}
