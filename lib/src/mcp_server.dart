import 'dart:async';
import 'dart:math';

import 'mcp_auth.dart';
import 'mcp_types.dart';

/// Core Model Context Protocol (MCP 2025-03-26) server implementation.
///
/// Register [McpTool]s, [McpResource]s, and [McpPrompt]s once, then expose them:
/// - Over HTTP in any Flint Dart app via `mcp.mountOnFlint(app)` (both `/mcp`
///   Streamable HTTP and `/mcp/openapi.json` for ChatGPT Custom GPT Actions).
/// - Over stdio for local CLI/desktop clients via `mcp.serveStdio()`.
class McpServer {
  McpServer({
    required this.name,
    required this.version,
    this.description,
    this.instructions,
    this.authenticator,
    this.protocolVersion = '2025-03-26',
  });

  final String name;
  final String version;
  final String? description;
  final String? instructions;
  final McpAuthenticator? authenticator;
  final String protocolVersion;

  final Map<String, McpTool> _tools = <String, McpTool>{};
  final Map<String, McpResource> _resources = <String, McpResource>{};
  final Map<String, McpPrompt> _prompts = <String, McpPrompt>{};
  final Set<String> _sessions = <String>{};
  final Random _random = Random.secure();

  List<McpTool> get tools => List<McpTool>.unmodifiable(_tools.values);
  List<McpResource> get resources =>
      List<McpResource>.unmodifiable(_resources.values);
  List<McpPrompt> get prompts => List<McpPrompt>.unmodifiable(_prompts.values);

  /// Registers a callable tool.
  void tool({
    required String name,
    required String description,
    required McpToolHandler handler,
    Map<String, dynamic>? inputSchema,
    bool? readOnly,
    bool? destructive,
    bool? idempotent,
    bool? openWorld,
    String? title,
  }) {
    final hasHints = readOnly != null ||
        destructive != null ||
        idempotent != null ||
        openWorld != null ||
        title != null;
    registerTool(
      McpTool(
        name: name,
        description: description,
        handler: handler,
        inputSchema: inputSchema ??
            const <String, dynamic>{
              'type': 'object',
              'properties': <String, dynamic>{},
            },
        annotations: hasHints
            ? McpToolAnnotations(
                title: title,
                readOnlyHint: readOnly,
                destructiveHint: destructive,
                idempotentHint: idempotent,
                openWorldHint: openWorld,
              )
            : null,
      ),
    );
  }

  /// Registers an [McpTool] instance.
  void registerTool(McpTool tool) {
    _tools[tool.name] = tool;
  }

  /// Registers a read-only resource.
  void resource({
    required String uri,
    required String name,
    required FutureOr<String> Function(McpToolContext context) reader,
    String? description,
    String mimeType = 'text/plain',
  }) {
    _resources[uri] = McpResource(
      uri: uri,
      name: name,
      reader: reader,
      description: description,
      mimeType: mimeType,
    );
  }

  /// Registers a prompt template.
  void prompt({
    required String name,
    required FutureOr<List<Map<String, dynamic>>> Function(
      McpToolContext context,
      Map<String, String> args,
    ) builder,
    String? description,
    List<McpPromptArgument> arguments = const <McpPromptArgument>[],
  }) {
    _prompts[name] = McpPrompt(
      name: name,
      builder: builder,
      description: description,
      arguments: arguments,
    );
  }

  /// Generates a new MCP session identifier.
  String createSession() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    final id = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    _sessions.add(id);
    return id;
  }

  /// Closes an active MCP session identifier.
  void closeSession(String? sessionId) {
    if (sessionId != null) {
      _sessions.remove(sessionId);
    }
  }

  /// Authenticates an incoming request using [authenticator], if configured.
  Future<McpAuthResult> authenticate(Map<String, String> headers) async {
    final auth = authenticator;
    if (auth == null) {
      return const McpAuthResult.authenticated(
        McpPrincipal(id: 'anonymous'),
      );
    }
    return await auth(headers);
  }

  /// Executes a single registered tool directly (used by both MCP `tools/call`
  /// and REST ChatGPT Custom GPT Actions).
  Future<McpToolResult> callTool(
    String toolName,
    Map<String, dynamic> args, {
    McpToolContext context = const McpToolContext(),
  }) async {
    final tool = _tools[toolName];
    if (tool == null) {
      return McpToolResult.error('Unknown tool: "$toolName".');
    }

    final requiredFields =
        (tool.inputSchema['required'] as List?)?.cast<String>() ??
            const <String>[];
    for (final field in requiredFields) {
      if (!args.containsKey(field) || args[field] == null) {
        return McpToolResult.error(
          'Missing required argument "$field" for tool "$toolName".',
        );
      }
    }

    try {
      return await tool.handler(context, args);
    } catch (e) {
      return McpToolResult.error('Tool "$toolName" failed: $e');
    }
  }

  /// Handles an incoming decoded JSON-RPC 2.0 payload (either a single
  /// `Map<String, dynamic>` or a batch `List<dynamic>`).
  ///
  /// Returns `null` when the payload consists solely of notifications.
  Future<dynamic> handleJsonRpc(
    dynamic payload, {
    McpToolContext context = const McpToolContext(),
  }) async {
    if (payload is List) {
      if (payload.isEmpty) {
        return _rpcError(null, -32600, 'Invalid Request: empty batch.');
      }
      final responses = <Map<String, dynamic>>[];
      for (final item in payload) {
        if (item is Map<String, dynamic>) {
          final res = await _handleSingleMessage(item, context);
          if (res != null) responses.add(res);
        } else {
          responses.add(
            _rpcError(null, -32600, 'Invalid Request in batch.'),
          );
        }
      }
      return responses.isEmpty ? null : responses;
    }

    if (payload is Map<String, dynamic>) {
      return _handleSingleMessage(payload, context);
    }

    return _rpcError(null, -32600, 'Invalid JSON-RPC Request.');
  }

  Future<Map<String, dynamic>?> _handleSingleMessage(
    Map<String, dynamic> message,
    McpToolContext context,
  ) async {
    final hasId = message.containsKey('id');
    final id = message['id'];
    final method = message['method'];
    final params = message['params'] is Map
        ? Map<String, dynamic>.from(message['params'] as Map)
        : const <String, dynamic>{};

    if (method is! String || method.isEmpty) {
      return hasId
          ? _rpcError(id, -32600, 'Invalid Request: missing method.')
          : null;
    }

    // Notifications (no `id`) do not expect a JSON-RPC response.
    if (!hasId || method.startsWith('notifications/')) {
      return null;
    }

    switch (method) {
      case 'initialize':
        return _rpcResult(id, <String, dynamic>{
          'protocolVersion': protocolVersion,
          'capabilities': <String, dynamic>{
            if (_tools.isNotEmpty) 'tools': <String, dynamic>{'listChanged': false},
            if (_resources.isNotEmpty)
              'resources': <String, dynamic>{
                'subscribe': false,
                'listChanged': false,
              },
            if (_prompts.isNotEmpty)
              'prompts': <String, dynamic>{'listChanged': false},
          },
          'serverInfo': <String, dynamic>{
            'name': name,
            'version': version,
          },
          if (instructions != null) 'instructions': instructions,
        });

      case 'ping':
        return _rpcResult(id, <String, dynamic>{});

      case 'tools/list':
        return _rpcResult(id, <String, dynamic>{
          'tools': _tools.values.map((t) => t.toMcpJson()).toList(),
        });

      case 'tools/call':
        final toolName = params['name'];
        if (toolName is! String || toolName.isEmpty) {
          return _rpcError(id, -32602, 'Invalid params: missing tool "name".');
        }
        if (!_tools.containsKey(toolName)) {
          return _rpcError(id, -32602, 'Unknown tool: "$toolName".');
        }
        final rawArgs = params['arguments'];
        final args = rawArgs is Map
            ? Map<String, dynamic>.from(rawArgs)
            : <String, dynamic>{};
        final result = await callTool(toolName, args, context: context);
        return _rpcResult(id, result.toJson());

      case 'resources/list':
        return _rpcResult(id, <String, dynamic>{
          'resources': _resources.values.map((r) => r.toMcpJson()).toList(),
        });

      case 'resources/read':
        final uri = params['uri'];
        if (uri is! String || uri.isEmpty) {
          return _rpcError(id, -32602, 'Invalid params: missing resource "uri".');
        }
        final resource = _resources[uri];
        if (resource == null) {
          return _rpcError(id, -32002, 'Resource not found: "$uri".');
        }
        try {
          final text = await resource.reader(context);
          return _rpcResult(id, <String, dynamic>{
            'contents': <Map<String, dynamic>>[
              <String, dynamic>{
                'uri': resource.uri,
                'mimeType': resource.mimeType,
                'text': text,
              },
            ],
          });
        } catch (e) {
          return _rpcError(id, -32603, 'Failed reading resource "$uri": $e');
        }

      case 'prompts/list':
        return _rpcResult(id, <String, dynamic>{
          'prompts': _prompts.values.map((p) => p.toMcpJson()).toList(),
        });

      case 'prompts/get':
        final promptName = params['name'];
        if (promptName is! String || promptName.isEmpty) {
          return _rpcError(id, -32602, 'Invalid params: missing prompt "name".');
        }
        final prompt = _prompts[promptName];
        if (prompt == null) {
          return _rpcError(id, -32602, 'Unknown prompt: "$promptName".');
        }
        final rawArgs = params['arguments'];
        final args = <String, String>{};
        if (rawArgs is Map) {
          rawArgs.forEach((k, v) {
            args[k.toString()] = v?.toString() ?? '';
          });
        }
        try {
          final messages = await prompt.builder(context, args);
          return _rpcResult(id, <String, dynamic>{
            if (prompt.description != null) 'description': prompt.description,
            'messages': messages,
          });
        } catch (e) {
          return _rpcError(id, -32603, 'Failed building prompt "$promptName": $e');
        }

      default:
        return _rpcError(id, -32601, 'Method not found: "$method".');
    }
  }

  Map<String, dynamic> _rpcResult(dynamic id, Map<String, dynamic> result) {
    return <String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'result': result,
    };
  }

  Map<String, dynamic> _rpcError(dynamic id, int code, String message) {
    return <String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'error': <String, dynamic>{
        'code': code,
        'message': message,
      },
    };
  }
}
