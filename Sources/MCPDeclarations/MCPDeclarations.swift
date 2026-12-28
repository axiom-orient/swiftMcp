import Foundation
@_exported import MCP

/// A declaration hint. Hosts determine authorization and approval policy.
public enum MCPActionKind: Sendable {
  case readOnly, mutation
}

public protocol MCPValue: Codable, Sendable {
  static var mcpSchema: MCPJSONValue { get }
}

public enum MCPDeclarationSchema {
  public static func object(properties: [String: MCPJSONValue], required: [String]) -> MCPJSONValue
  {
    .object([
      "type": .string("object"), "properties": .object(properties),
      "required": .array(required.map(MCPJSONValue.string)), "additionalProperties": .bool(false),
    ])
  }
}

extension String: MCPValue {
  public static var mcpSchema: MCPJSONValue { .object(["type": .string("string")]) }
}
extension Bool: MCPValue {
  public static var mcpSchema: MCPJSONValue { .object(["type": .string("boolean")]) }
}
extension Int: MCPValue {
  public static var mcpSchema: MCPJSONValue { .object(["type": .string("integer")]) }
}
extension Int64: MCPValue {
  public static var mcpSchema: MCPJSONValue { .object(["type": .string("integer")]) }
}
extension Double: MCPValue {
  public static var mcpSchema: MCPJSONValue { .object(["type": .string("number")]) }
}
extension UUID: MCPValue { public static var mcpSchema: MCPJSONValue { String.mcpSchema } }
extension Array: MCPValue where Element: MCPValue {
  public static var mcpSchema: MCPJSONValue {
    .object(["type": .string("array"), "items": Element.mcpSchema])
  }
}
extension Optional: MCPValue where Wrapped: MCPValue {
  // Optional properties may be omitted. Explicit null is outside this schema.
  public static var mcpSchema: MCPJSONValue { Wrapped.mcpSchema }
}

public enum MCPDeclarationError: Error {
  case invalidArguments, unavailable, unsupportedIntent
  case duplicateName(String)
  case invalidName(String)
}

public enum MCPValueCodec {
  public static func decode<T: MCPValue>(
    _ type: T.Type, key: String,
    from arguments: MCPJSONValue
  ) throws -> T {
    guard let fields = arguments.objectValue else { throw MCPDeclarationError.invalidArguments }
    return try JSONDecoder().decode(type, from: (fields[key] ?? .null).encoded())
  }

  public static func encode<T: Encodable>(_ value: T) throws -> MCPJSONValue {
    try .parse(JSONEncoder().encode(value))
  }
}

/// A local callable and its wire description. Calling it validates the arguments.
/// The host must authorize the operation before calling it.
public struct MCPDeclaredAction: Sendable {
  public let tool: MCPTool
  public let kind: MCPActionKind
  private let availability: @Sendable () async -> Bool
  private let validation: any MCPJSONSchemaValidationPlan
  private let handler: @Sendable (MCPJSONValue) async throws -> MCPJSONValue

  public init(
    name: String, description: String, kind: MCPActionKind, schema: MCPJSONValue,
    available: @escaping @Sendable () async -> Bool = { true },
    handler: @escaping @Sendable (MCPJSONValue) async throws -> MCPJSONValue
  ) throws {
    guard (1...128).contains(name.utf8.count),
      name.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
          || [45, 46, 95].contains($0)
      })
    else { throw MCPDeclarationError.invalidName(name) }
    self.availability = available
    guard let properties = schema.objectValue else { throw MCPDeclarationError.invalidArguments }
    self.tool = try MCPTool(
      name: name, description: description, inputSchema: properties,
      annotations: ["readOnlyHint": .bool(kind == .readOnly)])
    self.kind = kind
    self.validation = try MCPJSONSchemaValidator().compile(schema)
    self.handler = handler
  }

  public var isAvailable: Bool { get async { await availability() } }

  public func call(arguments: MCPJSONValue) async throws -> MCPJSONValue {
    try Task.checkCancellation()
    try validation.validate(arguments)
    guard await isAvailable else { throw MCPDeclarationError.unavailable }
    try Task.checkCancellation()
    return try await handler(arguments)
  }
}

public protocol MCPActionSource: Sendable {
  func mcpDeclarations() async throws -> [MCPDeclaredAction]
}

extension MCPActionSource {
  public func mcpActions() async throws -> [MCPDeclaredAction] {
    try await MCPDeclaredTools(mcpDeclarations()).available()
  }
}

@attached(peer, names: prefixed(__mcpAction_))
public macro MCPAction(
  _ kind: MCPActionKind, description: String, name: String? = nil,
  availableWhen: String? = nil
) =
  #externalMacro(module: "MCPDeclarationMacros", type: "MCPActionMacro")

@attached(member, names: named(mcpSchema))
@attached(extension, conformances: MCPValue)
public macro MCPEntity() =
  #externalMacro(module: "MCPDeclarationMacros", type: "MCPEntityMacro")

@attached(member, names: named(mcpDeclarations))
@attached(extension, conformances: MCPActionSource)
public macro MCPEntry() =
  #externalMacro(module: "MCPDeclarationMacros", type: "MCPEntryMacro")
