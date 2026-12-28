#if canImport(SwiftUI)
  import SwiftUI
  @_exported import MCPDeclarations

  /// One host-owned control in one window. The revision must change whenever
  /// the account, target, permission or editable state changes. nil disables it.
  @MainActor
  public struct MCPControl: MCPActionSource {
    private let declaration: @MainActor @Sendable () throws -> MCPDeclaredAction?

    public init<Value: MCPValue & Equatable>(
      _ name: String, description: String, binding: Binding<Value>,
      revision: @escaping @MainActor @Sendable () -> String?
    ) {
      declaration = {
        guard let token = revision(), !token.isEmpty else { return nil }
        let before = binding.wrappedValue
        return try Self.action(
          name, description, token: token, revision: revision,
          fields: ["value": Value.mcpSchema]
        ) { input in
          let desired = try MCPValueCodec.decode(Value.self, key: "value", from: input)
          let current = binding.wrappedValue
          guard current == before else { throw MCPDeclarationError.unavailable }
          if current != desired { binding.wrappedValue = desired }
          let observed = binding.wrappedValue
          guard observed == desired else { throw MCPDeclarationError.unavailable }
          return try MCPValueCodec.encode(observed)
        }
      }
    }

    /// Use the same synchronous command as the button. Observe the postcondition
    /// before returning. Asynchronous storage belongs in a typed service action.
    public init(
      _ name: String, description: String,
      revision: @escaping @MainActor @Sendable () -> String?,
      activate: @escaping @MainActor @Sendable () throws -> Void,
      verified: @escaping @MainActor @Sendable () -> Bool
    ) {
      declaration = {
        guard let token = revision(), !token.isEmpty else { return nil }
        return try Self.action(name, description, token: token, revision: revision, fields: [:]) {
          _ in
          guard !verified() else { throw MCPDeclarationError.unavailable }
          try activate()
          guard verified() else { throw MCPDeclarationError.unavailable }
          return .bool(true)
        }
      }
    }

    public func mcpDeclarations() async throws -> [MCPDeclaredAction] {
      try Task.checkCancellation()
      guard let action = try declaration() else { return [] }
      return [action]
    }

    private static func action(
      _ name: String, _ description: String, token: String,
      revision: @escaping @MainActor @Sendable () -> String?,
      fields: [String: MCPJSONValue],
      perform: @escaping @MainActor @Sendable (MCPJSONValue) throws -> MCPJSONValue
    ) throws -> MCPDeclaredAction {
      var properties = fields
      properties["revision"] = .object([
        "type": .string("string"), "enum": .array([.string(token)]),
      ])
      return try MCPDeclaredAction(
        name: name, description: description, kind: .mutation,
        schema: MCPDeclarationSchema.object(
          properties: properties, required: properties.keys.sorted()),
        available: { await revision() == token },
        handler: { input in
          try await MainActor.run {
            try Task.checkCancellation()
            guard revision() == token else { throw MCPDeclarationError.unavailable }
            return try perform(input)
          }
        })
    }
  }
#endif
