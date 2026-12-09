import 'dart:async';
import 'dart:math';

import 'mcp_auth.dart';
import 'mcp_types.dart';

/// Core Model Context Protocol (MCP `2025-06-18` / `2025-03-26` / `2024-11-05`)
/// server implementation.
///
/// Register [McpTool]s, [McpResource]s, [McpResourceTemplate]s, and
/// [McpPrompt]s once, then expose them:
/// - Over HTTP in any Flint Dart app via `mcp.mountOnFlint(app)` (both `/mcp`
///   Streamable HTTP and `/mcp/openapi.json` for ChatGPT Custom GPT Actions).
/// - Over stdio for local CLI/desktop clients via `mcp.serveStdio()`.
class McpServer {
  McpServer({
    required this.name,
    required this.version,
    this.description,
    this.instructions,
    this.instructionsBuilder,
    this.authenticator,
    this.protocolVersion = '2025-03-26',
    this.supportedProtocolVersions = defaultSupportedProtocolVersions,
    this.cleanEmptyOptionalStrings = false,
    this.validateArguments = true,
    this.onToolCall,
  });

  /// MCP protocol revisions supported during `initialize` negotiation.
  static const List<String> defaultSupportedProtocolVersions = <String>[
    '2025-06-18',
    '2025-03-26',
    '2024-11-05',
  ];

  final String name;
  final String version;
  final String? description;
  final String? instructions;

  /// Optional per-request/per-tenant instructions builder invoked during
  /// `initialize`. Falls back to static [instructions] when omitted or `null`.
  final FutureOr<String?> Function(McpToolContext context)? instructionsBuilder;

  final McpAuthenticator? authenticator;
  final String protocolVersion;
  final List<String> supportedProtocolVersions;

  /// When `true`, strips `null` and blank string values from incoming tool
  /// arguments (except keys listed in `McpTool.preserveEmptyArgKeys`) before
  /// schema validation and handler execution.
  final bool cleanEmptyOptionalStrings;

  /// Validates incoming tool arguments against each tool's JSON Schema
  /// (`required`, `type`, `enum`, `minimum`/`maximum`, `minLength`/`maxLength`,
  /// `minItems`/`maxItems`, and `additionalProperties`).
  final bool validateArguments;

  /// Optional observer invoked after every tool call for audit logging/metrics.
  final FutureOr<void> Function(McpToolCallEvent event)? onToolCall;

  final Map<String, McpTool> _tools = <String, McpTool>{};
  final Map<String, McpResource> _resources = <String, McpResource>{};
  final List<McpResourceTemplate> _resourceTemplates = <McpResourceTemplate>[];
  final Map<String, McpPrompt> _prompts = <String, McpPrompt>{};
  final Set<String> _sessions = <String>{};
  final Random _random = Random.secure();

  List<McpTool> get tools => List<McpTool>.unmodifiable(_tools.values);
  List<McpResource> get resources =>
      List<McpResource>.unmodifiable(_resources.values);
  List<McpResourceTemplate> get resourceTemplates =>
      List<McpResourceTemplate>.unmodifiable(_resourceTemplates);
  List<McpPrompt> get prompts => List<McpPrompt>.unmodifiable(_prompts.values);

  /// Negotiates the protocol version requested by a client against
  /// [supportedProtocolVersions], falling back to [protocolVersion].
  String negotiateProtocolVersion(String? requested) {
    final trimmed = requested?.trim() ?? '';
    if (trimmed.isNotEmpty && supportedProtocolVersions.contains(trimmed)) {
      return trimmed;
    }
    return protocolVersion;
  }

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
    List<String> requiredScopes = const <String>[],
    List<String> preserveEmptyArgKeys = const <String>[],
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
        requiredScopes: requiredScopes,
        preserveEmptyArgKeys: preserveEmptyArgKeys,
      ),
    );
  }

  /// Registers an [McpTool] instance.
  void registerTool(McpTool tool) {
    _tools[tool.name] = tool;
  }

  /// Registers a static read-only resource.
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

  /// Registers a parameterized read-only resource template
  /// (e.g. `pulsehr://tasks/{taskId}`).
  void resourceTemplate({
    required String uriTemplate,
    required String name,
    required FutureOr<String> Function(
      McpToolContext context,
      Map<String, String> params,
    ) reader,
    String? description,
    String mimeType = 'application/json',
  }) {
    _resourceTemplates.add(
      McpResourceTemplate(
        uriTemplate: uriTemplate,
        name: name,
        reader: reader,
        description: description,
        mimeType: mimeType,
      ),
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

  /// Returns `true` if [sessionId] is an active session created by this server.
  bool hasSession(String? sessionId) =>
      sessionId != null && _sessions.contains(sessionId);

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
    final sw = Stopwatch()..start();
    final tool = _tools[toolName];
    if (tool == null) {
      return McpToolResult.error('Unknown tool: "$toolName".');
    }

    if (tool.requiredScopes.isNotEmpty) {
      final principal = context.principal;
      if (principal == null) {
        return McpToolResult.error(
          'Unauthorized: authentication required for tool "$toolName".',
        );
      }
      for (final scope in tool.requiredScopes) {
        if (!principal.hasScope(scope)) {
          return McpToolResult.error(
            'Forbidden: missing required scope "$scope" for tool "$toolName".',
          );
        }
      }
    }

    final effectiveArgs = cleanEmptyOptionalStrings
        ? McpArgs.clean(
            args,
            preserveEmptyKeys: tool.preserveEmptyArgKeys,
          )
        : args;

    if (validateArguments) {
      final validationError = _validateObjectSchema(
        effectiveArgs,
        tool.inputSchema,
        toolName: toolName,
      );
      if (validationError != null) {
        return McpToolResult.error(validationError);
      }
    } else {
      final requiredFields =
          (tool.inputSchema['required'] as List?)?.cast<String>() ??
              const <String>[];
      for (final field in requiredFields) {
        if (!effectiveArgs.containsKey(field) || effectiveArgs[field] == null) {
          return McpToolResult.error(
            'Missing required argument "$field" for tool "$toolName".',
          );
        }
      }
    }

    McpToolResult result;
    try {
      result = await tool.handler(context, effectiveArgs);
    } catch (e) {
      result = McpToolResult.error('Tool "$toolName" failed: $e');
    }

    sw.stop();
    final observer = onToolCall;
    if (observer != null) {
      try {
        await observer(
          McpToolCallEvent(
            toolName: toolName,
            args: effectiveArgs,
            context: context,
            result: result,
            duration: sw.elapsed,
          ),
        );
      } catch (_) {}
    }

    return result;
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
        final requestedVersion = params['protocolVersion'] is String
            ? params['protocolVersion'] as String
            : null;
        final negotiatedVersion = negotiateProtocolVersion(requestedVersion);
        final dynamicInstructions = instructionsBuilder != null
            ? await instructionsBuilder!(context)
            : instructions;
        final hasResources =
            _resources.isNotEmpty || _resourceTemplates.isNotEmpty;
        return _rpcResult(id, <String, dynamic>{
          'protocolVersion': negotiatedVersion,
          'capabilities': <String, dynamic>{
            if (_tools.isNotEmpty)
              'tools': <String, dynamic>{'listChanged': false},
            if (hasResources)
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
          if (dynamicInstructions != null && dynamicInstructions.isNotEmpty)
            'instructions': dynamicInstructions,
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

      case 'resources/templates/list':
        return _rpcResult(id, <String, dynamic>{
          'resourceTemplates':
              _resourceTemplates.map((t) => t.toMcpJson()).toList(),
        });

      case 'resources/read':
        final uri = params['uri'];
        if (uri is! String || uri.isEmpty) {
          return _rpcError(
            id,
            -32602,
            'Invalid params: missing resource "uri".',
          );
        }
        final resource = _resources[uri];
        if (resource != null) {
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
            return _rpcError(
              id,
              -32603,
              'Failed reading resource "$uri": $e',
            );
          }
        }
        for (final template in _resourceTemplates) {
          final matchedParams = template.match(uri);
          if (matchedParams != null) {
            try {
              final text = await template.reader(context, matchedParams);
              return _rpcResult(id, <String, dynamic>{
                'contents': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'uri': uri,
                    'mimeType': template.mimeType,
                    'text': text,
                  },
                ],
              });
            } catch (e) {
              return _rpcError(
                id,
                -32603,
                'Failed reading resource "$uri": $e',
              );
            }
          }
        }
        return _rpcError(id, -32002, 'Resource not found: "$uri".');

      case 'prompts/list':
        return _rpcResult(id, <String, dynamic>{
          'prompts': _prompts.values.map((p) => p.toMcpJson()).toList(),
        });

      case 'prompts/get':
        final promptName = params['name'];
        if (promptName is! String || promptName.isEmpty) {
          return _rpcError(
            id,
            -32602,
            'Invalid params: missing prompt "name".',
          );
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
          return _rpcError(
            id,
            -32603,
            'Failed building prompt "$promptName": $e',
          );
        }

      default:
        return _rpcError(id, -32601, 'Method not found: "$method".');
    }
  }

  String? _validateObjectSchema(
    Map<String, dynamic> args,
    Map<String, dynamic> schema, {
    required String toolName,
    String pathPrefix = '',
  }) {
    final requiredFields = (schema['required'] as List?)?.cast<String>() ??
        const <String>[];
    for (final field in requiredFields) {
      if (!args.containsKey(field) || args[field] == null) {
        final label = pathPrefix.isEmpty ? field : '$pathPrefix.$field';
        return 'Missing required argument "$label" for tool "$toolName".';
      }
    }

    final properties = schema['properties'] is Map
        ? Map<String, dynamic>.from(schema['properties'] as Map)
        : const <String, dynamic>{};

    if (schema['additionalProperties'] == false) {
      for (final key in args.keys) {
        if (!properties.containsKey(key)) {
          final label = pathPrefix.isEmpty ? key : '$pathPrefix.$key';
          return 'Unexpected argument "$label" for tool "$toolName".';
        }
      }
    }

    for (final entry in args.entries) {
      final propRaw = properties[entry.key];
      if (propRaw is! Map) continue;
      final propSchema = Map<String, dynamic>.from(propRaw);
      final label = pathPrefix.isEmpty ? entry.key : '$pathPrefix.${entry.key}';
      final err = _validateValue(
        entry.value,
        propSchema,
        label: label,
        toolName: toolName,
      );
      if (err != null) return err;
    }

    return null;
  }

  String? _validateValue(
    dynamic value,
    Map<String, dynamic> schema, {
    required String label,
    required String toolName,
  }) {
    if (value == null) return null;

    final expectedType = schema['type'] as String?;
    switch (expectedType) {
      case 'string':
        if (value is! String) {
          return 'Invalid argument "$label" for tool "$toolName": expected string.';
        }
        final minLength = schema['minLength'];
        if (minLength is int && value.length < minLength) {
          return 'Invalid argument "$label" for tool "$toolName": minimum length is $minLength.';
        }
        final maxLength = schema['maxLength'];
        if (maxLength is int && value.length > maxLength) {
          return 'Invalid argument "$label" for tool "$toolName": maximum length is $maxLength.';
        }
        final pattern = schema['pattern'];
        if (pattern is String && !RegExp(pattern).hasMatch(value)) {
          return 'Invalid argument "$label" for tool "$toolName": does not match required pattern.';
        }
        break;

      case 'integer':
        if (value is! int) {
          return 'Invalid argument "$label" for tool "$toolName": expected integer.';
        }
        final min = schema['minimum'];
        if (min is num && value < min) {
          return 'Invalid argument "$label" for tool "$toolName": must be >= $min.';
        }
        final max = schema['maximum'];
        if (max is num && value > max) {
          return 'Invalid argument "$label" for tool "$toolName": must be <= $max.';
        }
        break;

      case 'number':
        if (value is! num) {
          return 'Invalid argument "$label" for tool "$toolName": expected number.';
        }
        final min = schema['minimum'];
        if (min is num && value < min) {
          return 'Invalid argument "$label" for tool "$toolName": must be >= $min.';
        }
        final max = schema['maximum'];
        if (max is num && value > max) {
          return 'Invalid argument "$label" for tool "$toolName": must be <= $max.';
        }
        break;

      case 'boolean':
        if (value is! bool) {
          return 'Invalid argument "$label" for tool "$toolName": expected boolean.';
        }
        break;

      case 'array':
        if (value is! List) {
          return 'Invalid argument "$label" for tool "$toolName": expected array.';
        }
        final minItems = schema['minItems'];
        if (minItems is int && value.length < minItems) {
          return 'Invalid argument "$label" for tool "$toolName": requires at least $minItems item(s).';
        }
        final maxItems = schema['maxItems'];
        if (maxItems is int && value.length > maxItems) {
          return 'Invalid argument "$label" for tool "$toolName": allows at most $maxItems item(s).';
        }
        final itemSchemaRaw = schema['items'];
        if (itemSchemaRaw is Map) {
          final itemSchema = Map<String, dynamic>.from(itemSchemaRaw);
          for (var i = 0; i < value.length; i++) {
            final err = _validateValue(
              value[i],
              itemSchema,
              label: '$label[$i]',
              toolName: toolName,
            );
            if (err != null) return err;
          }
        }
        break;

      case 'object':
        if (value is! Map) {
          return 'Invalid argument "$label" for tool "$toolName": expected object.';
        }
        final nested = Map<String, dynamic>.from(value);
        return _validateObjectSchema(
          nested,
          schema,
          toolName: toolName,
          pathPrefix: label,
        );
    }

    final enumValues = schema['enum'];
    if (enumValues is List && !enumValues.contains(value)) {
      return 'Invalid argument "$label" for tool "$toolName": must be one of ${enumValues.join(', ')}.';
    }

    return null;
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
