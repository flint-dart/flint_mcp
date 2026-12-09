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
    this.requiredScopes = const <String>[],
    this.preserveEmptyArgKeys = const <String>[],
  });

  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
  final McpToolAnnotations? annotations;
  final McpToolHandler handler;

  /// Optional OAuth/API-key scopes required on [McpToolContext.principal]
  /// before executing this tool.
  final List<String> requiredScopes;

  /// Optional argument keys whose empty-string values (`""`) should be
  /// preserved when `cleanEmptyOptionalStrings` is enabled on [McpServer]
  /// (for example, passing `dueDate: ""` to clear a field).
  final List<String> preserveEmptyArgKeys;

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

/// A parameterized read-only resource template exposed over MCP
/// (`resources/templates/list` and dynamic `resources/read`).
///
/// Example `uriTemplate`: `'pulsehr://tasks/{taskId}'`.
class McpResourceTemplate {
  McpResourceTemplate({
    required this.uriTemplate,
    required this.name,
    required this.reader,
    this.description,
    this.mimeType = 'application/json',
  }) : _matcher = _compileTemplate(uriTemplate);

  final String uriTemplate;
  final String name;
  final String? description;
  final String mimeType;
  final FutureOr<String> Function(
    McpToolContext context,
    Map<String, String> params,
  ) reader;

  final _CompiledUriTemplate _matcher;

  /// Matches [uri] against [uriTemplate] and returns decoded template
  /// parameters, or `null` if it does not match.
  Map<String, String>? match(String uri) => _matcher.match(uri);

  Map<String, dynamic> toMcpJson() {
    return <String, dynamic>{
      'uriTemplate': uriTemplate,
      'name': name,
      if (description != null) 'description': description,
      'mimeType': mimeType,
    };
  }

  static _CompiledUriTemplate _compileTemplate(String template) {
    final paramNames = <String>[];
    final buffer = StringBuffer('^');
    final tokenPattern = RegExp(r'\{([a-zA-Z_][a-zA-Z0-9_]*)\}');
    var cursor = 0;
    for (final match in tokenPattern.allMatches(template)) {
      if (match.start > cursor) {
        buffer.write(RegExp.escape(template.substring(cursor, match.start)));
      }
      paramNames.add(match.group(1)!);
      buffer.write('([^/]+)');
      cursor = match.end;
    }
    if (cursor < template.length) {
      buffer.write(RegExp.escape(template.substring(cursor)));
    }
    buffer.write(r'$');
    return _CompiledUriTemplate(RegExp(buffer.toString()), paramNames);
  }
}

class _CompiledUriTemplate {
  const _CompiledUriTemplate(this.regex, this.paramNames);

  final RegExp regex;
  final List<String> paramNames;

  Map<String, String>? match(String uri) {
    final m = regex.firstMatch(uri);
    if (m == null) return null;
    final out = <String, String>{};
    for (var i = 0; i < paramNames.length; i++) {
      final raw = m.group(i + 1) ?? '';
      try {
        out[paramNames[i]] = Uri.decodeComponent(raw);
      } catch (_) {
        out[paramNames[i]] = raw;
      }
    }
    return out;
  }
}

/// Telemetry/audit event emitted after each MCP or Action tool execution.
class McpToolCallEvent {
  const McpToolCallEvent({
    required this.toolName,
    required this.args,
    required this.context,
    required this.result,
    required this.duration,
  });

  final String toolName;
  final Map<String, dynamic> args;
  final McpToolContext context;
  final McpToolResult result;
  final Duration duration;
}

/// Helper utilities for normalizing LLM-supplied tool arguments.
class McpArgs {
  McpArgs._();

  /// Strips `null` values and blank optional strings (`""` / whitespace-only)
  /// that LLMs frequently send for unset optional parameters.
  ///
  /// Keys listed in [preserveEmptyKeys] retain empty strings (for example,
  /// allowing `dueDate: ""` to explicitly clear a value).
  static Map<String, dynamic> clean(
    Map<String, dynamic> raw, {
    Iterable<String> preserveEmptyKeys = const <String>[],
  }) {
    final keep = preserveEmptyKeys.toSet();
    final out = <String, dynamic>{};
    raw.forEach((key, value) {
      if (value == null) return;
      if (!keep.contains(key) && value is String && value.trim().isEmpty) {
        return;
      }
      out[key] = value;
    });
    return out;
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
    String? description,
    bool additionalProperties = false,
  }) {
    return <String, dynamic>{
      'type': 'object',
      if (description != null) 'description': description,
      'properties': properties,
      if (required.isNotEmpty) 'required': required,
      'additionalProperties': additionalProperties,
    };
  }

  static Map<String, dynamic> string({
    String? description,
    List<String>? enumValues,
    int? minLength,
    int? maxLength,
    String? pattern,
    String? format,
    String? defaultValue,
  }) {
    return <String, dynamic>{
      'type': 'string',
      if (description != null) 'description': description,
      if (enumValues != null) 'enum': enumValues,
      if (minLength != null) 'minLength': minLength,
      if (maxLength != null) 'maxLength': maxLength,
      if (pattern != null) 'pattern': pattern,
      if (format != null) 'format': format,
      if (defaultValue != null) 'default': defaultValue,
    };
  }

  static Map<String, dynamic> integer({
    String? description,
    int? minimum,
    int? maximum,
    int? defaultValue,
  }) {
    return <String, dynamic>{
      'type': 'integer',
      if (description != null) 'description': description,
      if (minimum != null) 'minimum': minimum,
      if (maximum != null) 'maximum': maximum,
      if (defaultValue != null) 'default': defaultValue,
    };
  }

  static Map<String, dynamic> number({
    String? description,
    num? minimum,
    num? maximum,
    num? defaultValue,
  }) {
    return <String, dynamic>{
      'type': 'number',
      if (description != null) 'description': description,
      if (minimum != null) 'minimum': minimum,
      if (maximum != null) 'maximum': maximum,
      if (defaultValue != null) 'default': defaultValue,
    };
  }

  static Map<String, dynamic> boolean({
    String? description,
    bool? defaultValue,
  }) {
    return <String, dynamic>{
      'type': 'boolean',
      if (description != null) 'description': description,
      if (defaultValue != null) 'default': defaultValue,
    };
  }

  static Map<String, dynamic> array(
    Map<String, dynamic> items, {
    String? description,
    int? minItems,
    int? maxItems,
    bool? uniqueItems,
  }) {
    return <String, dynamic>{
      'type': 'array',
      'items': items,
      if (description != null) 'description': description,
      if (minItems != null) 'minItems': minItems,
      if (maxItems != null) 'maxItems': maxItems,
      if (uniqueItems != null) 'uniqueItems': uniqueItems,
    };
  }
}
