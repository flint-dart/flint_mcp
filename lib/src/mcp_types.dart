import 'dart:async';
import 'dart:convert';

import 'mcp_auth.dart';

/// Execution context passed to tool, resource, and prompt handlers.
class McpToolContext {
  const McpToolContext({
    this.principal,
    this.sessionId,
    this.headers = const <String, String>{},
  });

  final McpPrincipal? principal;
  final String? sessionId;
  final Map<String, String> headers;
}

/// Optional MCP tool behavior hints used by ChatGPT and other AI clients
/// to determine whether confirmation is required before running a tool.
class McpToolAnnotations {
  const McpToolAnnotations({
    this.title,
    this.readOnlyHint,
    this.destructiveHint,
    this.idempotentHint,
    this.openWorldHint,
  });

  final String? title;
  final bool? readOnlyHint;
  final bool? destructiveHint;
  final bool? idempotentHint;
  final bool? openWorldHint;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      if (title != null) 'title': title,
      if (readOnlyHint != null) 'readOnlyHint': readOnlyHint,
      if (destructiveHint != null) 'destructiveHint': destructiveHint,
      if (idempotentHint != null) 'idempotentHint': idempotentHint,
      if (openWorldHint != null) 'openWorldHint': openWorldHint,
    };
  }
}

/// Result returned by an [McpTool] handler.
class McpToolResult {
  const McpToolResult({
    required this.content,
    this.structuredContent,
    this.isError = false,
  });

  /// Returns plain text to the model.
  factory McpToolResult.text(String text, {bool isError = false}) {
    return McpToolResult(
      content: <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': text},
      ],
      isError: isError,
    );
  }

  /// Returns structured JSON data along with a readable JSON text block so
  /// both MCP 2025-03-26 clients (ChatGPT) and older clients can consume it.
  factory McpToolResult.json(
    Map<String, dynamic> data, {
    String? summary,
    bool isError = false,
  }) {
    return McpToolResult(
      content: <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'text',
          'text': summary ?? jsonEncode(data),
        },
      ],
      structuredContent: data,
      isError: isError,
    );
  }

  /// Returns a tool-level error message (sets `isError: true`).
  factory McpToolResult.error(String message) {
    return McpToolResult.text(message, isError: true);
  }

  final List<Map<String, dynamic>> content;
  final Map<String, dynamic>? structuredContent;
  final bool isError;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'content': content,
      if (structuredContent != null) 'structuredContent': structuredContent,
      if (isError) 'isError': true,
    };
  }
}

/// Handler signature for an [McpTool].
typedef McpToolHandler = FutureOr<McpToolResult> Function(
  McpToolContext context,
  Map<String, dynamic> args,
);

/// A callable tool exposed over MCP (`tools/call`) and ChatGPT OpenAPI Actions.
class McpTool {
  const McpTool({
    required this.name,
    required this.description,
    required this.handler,
    this.inputSchema = const <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{},
    },
    this.annotations,
  });

  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
  final McpToolAnnotations? annotations;
  final McpToolHandler handler;

  Map<String, dynamic> toMcpJson() {
    final ann = annotations?.toJson();
    return <String, dynamic>{
      'name': name,
      'description': description,
      'inputSchema': inputSchema,
      if (ann != null && ann.isNotEmpty) 'annotations': ann,
    };
  }
}

/// A read-only data resource exposed over MCP (`resources/list`, `resources/read`).
class McpResource {
  const McpResource({
    required this.uri,
    required this.name,
    required this.reader,
    this.description,
    this.mimeType = 'text/plain',
  });

  final String uri;
  final String name;
  final String? description;
  final String mimeType;
  final FutureOr<String> Function(McpToolContext context) reader;

  Map<String, dynamic> toMcpJson() {
    return <String, dynamic>{
      'uri': uri,
      'name': name,
      if (description != null) 'description': description,
      'mimeType': mimeType,
    };
  }
}

/// Prompt argument descriptor for [McpPrompt].
class McpPromptArgument {
  const McpPromptArgument({
    required this.name,
    this.description,
    this.required = false,
  });

  final String name;
  final String? description;
  final bool required;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'name': name,
      if (description != null) 'description': description,
      'required': required,
    };
  }
}

/// A reusable prompt template exposed over MCP (`prompts/list`, `prompts/get`).
class McpPrompt {
  const McpPrompt({
    required this.name,
    required this.builder,
    this.description,
    this.arguments = const <McpPromptArgument>[],
  });

  final String name;
  final String? description;
  final List<McpPromptArgument> arguments;
  final FutureOr<List<Map<String, dynamic>>> Function(
    McpToolContext context,
    Map<String, String> args,
  ) builder;

  Map<String, dynamic> toMcpJson() {
    return <String, dynamic>{
      'name': name,
      if (description != null) 'description': description,
      if (arguments.isNotEmpty)
        'arguments': arguments.map((a) => a.toJson()).toList(),
    };
  }
}

/// Lightweight helper for building JSON Schema objects for tool inputs.
class McpSchema {
  McpSchema._();

  static Map<String, dynamic> object(
    Map<String, Map<String, dynamic>> properties, {
    List<String> required = const <String>[],
  }) {
    return <String, dynamic>{
      'type': 'object',
      'properties': properties,
      if (required.isNotEmpty) 'required': required,
      'additionalProperties': false,
    };
  }

  static Map<String, dynamic> string({
    String? description,
    List<String>? enumValues,
  }) {
    return <String, dynamic>{
      'type': 'string',
      if (description != null) 'description': description,
      if (enumValues != null) 'enum': enumValues,
    };
  }

  static Map<String, dynamic> integer({
    String? description,
    int? minimum,
    int? maximum,
  }) {
    return <String, dynamic>{
      'type': 'integer',
      if (description != null) 'description': description,
      if (minimum != null) 'minimum': minimum,
      if (maximum != null) 'maximum': maximum,
    };
  }

  static Map<String, dynamic> number({String? description}) {
    return <String, dynamic>{
      'type': 'number',
      if (description != null) 'description': description,
    };
  }

  static Map<String, dynamic> boolean({String? description}) {
    return <String, dynamic>{
      'type': 'boolean',
      if (description != null) 'description': description,
    };
  }

  static Map<String, dynamic> array(
    Map<String, dynamic> items, {
    String? description,
  }) {
    return <String, dynamic>{
      'type': 'array',
      'items': items,
      if (description != null) 'description': description,
    };
  }
}
