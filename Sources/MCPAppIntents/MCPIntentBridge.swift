#if canImport(AppIntents)
  import AppIntents
  import Foundation
  @_exported import MCPDeclarations

  public protocol MCPIntentDeclaration: AppIntent {
    static func mcpIntentAction() throws -> MCPDeclaredAction
  }

  public struct MCPIntentSource: MCPActionSource {
    private let intents: [any MCPIntentDeclaration.Type]

    public init(_ intents: [any MCPIntentDeclaration.Type]) {
      self.intents = intents
    }

    public func mcpDeclarations() throws -> [MCPDeclaredAction] {
      try intents.map { try $0.mcpIntentAction() }
    }
  }

  @attached(member, names: named(mcpIntentAction))
  @attached(extension, conformances: MCPIntentDeclaration)
  public macro MCPIntent(_ kind: MCPActionKind, description: String, name: String? = nil) =
    #externalMacro(module: "MCPDeclarationMacros", type: "MCPIntentMacro")

  /// Explicit App Intent adaptation. System authentication and foreground execution remain
  /// the responsibility of the system; this bridge accepts background, always-allowed intents only.
  public enum MCPIntentBridge {
    public static func check<I: AppIntent>(_ type: I.Type) throws {
      if #available(iOS 27, macOS 27, *) {
        guard I.allowedExecutionTargets == .default || I.allowedExecutionTargets.contains(.main)
        else {
          throw MCPDeclarationError.unsupportedIntent
        }
      }
      let background: Bool
      if #available(iOS 26, macOS 26, *) {
        background = I.supportedModes == .background
      } else {
        background = opensInBackground(type)
      }
      guard I.authenticationPolicy == .alwaysAllowed, background else {
        throw MCPDeclarationError.unsupportedIntent
      }
    }

    @available(iOS, introduced: 16, obsoleted: 26)
    @available(macOS, introduced: 13, obsoleted: 26)
    private static func opensInBackground<I: AppIntent>(_ type: I.Type) -> Bool {
      !I.openAppWhenRun
    }

    private static func checkEntity<T: AppEntity>(_ type: T.Type) throws {
      if #available(iOS 27.3, macOS 27.3, *) {
        guard T.authenticationPolicy == .alwaysAllowed else {
          throw MCPDeclarationError.unsupportedIntent
        }
      }
    }

    public static func schema<T: MCPValue>(_ type: T.Type) -> MCPJSONValue { T.mcpSchema }
    public static func schema<T: AppEntity>(_ type: T.Type) -> MCPJSONValue { String.mcpSchema }
    public static func schema<T: AppEntity>(_ type: T?.Type) -> MCPJSONValue { String.mcpSchema }
    public static func schema<T: AppEntity>(_ type: [T].Type) -> MCPJSONValue {
      .object(["type": .string("array"), "items": String.mcpSchema, "maxItems": .integer(64)])
    }

    public static func decode<T: MCPValue>(
      _ type: T.Type, key: String,
      from arguments: MCPJSONValue
    ) async throws -> T {
      try MCPValueCodec.decode(type, key: key, from: arguments)
    }

    public static func decode<T: AppEntity>(
      _ type: T.Type, key: String,
      from arguments: MCPJSONValue
    ) async throws -> T {
      guard let raw = arguments.objectValue?[key]?.stringValue,
        let id = T.ID.entityIdentifier(for: raw)
      else { throw MCPDeclarationError.invalidArguments }
      try Task.checkCancellation()
      try checkEntity(type)
      let matches = try await T.defaultQuery.entities(for: [id])
      guard matches.count == 1, matches[0].id == id else {
        throw MCPDeclarationError.invalidArguments
      }
      return matches[0]
    }

    public static func decode<T: AppEntity>(
      _ type: T?.Type, key: String,
      from arguments: MCPJSONValue
    ) async throws -> T? {
      guard let value = arguments.objectValue?[key], value != .null else { return nil }
      return try await decode(T.self, key: key, from: arguments)
    }

    public static func decode<T: AppEntity>(
      _ type: [T].Type, key: String,
      from arguments: MCPJSONValue
    ) async throws -> [T] {
      guard let value = arguments.objectValue?[key], case .array(let values) = value,
        values.count <= 64
      else { throw MCPDeclarationError.invalidArguments }
      let ids = try values.map { value -> T.ID in
        guard let raw = value.stringValue, let id = T.ID.entityIdentifier(for: raw)
        else { throw MCPDeclarationError.invalidArguments }
        return id
      }
      guard Set(ids).count == ids.count else { throw MCPDeclarationError.invalidArguments }
      try checkEntity(T.self)
      try Task.checkCancellation()
      let entities = try await T.defaultQuery.entities(for: ids)
      guard entities.count == ids.count, Set(entities.map(\.id)).count == ids.count
      else { throw MCPDeclarationError.invalidArguments }
      return try ids.map { id in
        guard let entity = entities.first(where: { $0.id == id }) else {
          throw MCPDeclarationError.invalidArguments
        }
        return entity
      }
    }

    public static func perform<I: AppIntent>(_ intent: I) async throws -> MCPJSONValue {
      try check(I.self)
      try Task.checkCancellation()
      let result = try await intent.perform()
      guard let payload = result.value else { return .null }
      func entityValue<T: AppEntity>(_ entity: T) throws -> MCPJSONValue {
        try checkEntity(T.self)
        return .object([
          "id": .string(entity.id.entityIdentifierString),
          "title": .string(String(localized: entity.displayRepresentation.title)),
        ])
      }
      if let entity = payload as? any AppEntity { return try entityValue(entity) }
      if let entities = payload as? [any AppEntity] {
        return .array(try entities.map { try entityValue($0) })
      }
      guard let encodable = payload as? any Encodable else {
        throw MCPDeclarationError.unsupportedIntent
      }
      return try MCPValueCodec.encode(encodable)
    }
  }
#endif
