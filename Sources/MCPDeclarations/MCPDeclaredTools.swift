import Foundation
import MCP

/// A host-issued command identity, independent of the JSON-RPC request ID.
/// Scope must identify the authorized principal and workspace.
public struct MCPCommandID: Sendable, Hashable {
  let scope: String
  let key: String

  public init(scope: String, key: String) throws {
    guard (1...256).contains(scope.utf8.count), (1...256).contains(key.utf8.count) else {
      throw MCPDeclarationError.invalidArguments
    }
    self.scope = scope
    self.key = key
  }
}

public enum MCPAccess: Sendable {
  case denied
  case read
  case write(MCPCommandID)
}

/// Process-local admission. Keep uncertain outcomes reserved. Cross-process
/// effects also need a durable uniqueness constraint at the destination.
public actor MCPCommandLedger {
  public enum Failure: Error, Equatable { case duplicate, full }
  private let capacity: Int
  private var admitted = Set<MCPCommandID>()

  public init(capacity: Int = 4096) { self.capacity = capacity }

  public func claim(_ id: MCPCommandID) throws {
    try Task.checkCancellation()
    guard !admitted.contains(id) else { throw Failure.duplicate }
    guard admitted.count < capacity else { throw Failure.full }
    admitted.insert(id)
  }
}

public struct MCPDeclaredTools: Sendable {
  private let actions: [String: MCPDeclaredAction]
  private let ordered: [MCPDeclaredAction]

  /// Resolve sources in registration order. Reject collisions before checking availability.
  public init(sources: [any MCPActionSource]) async throws {
    var declarations: [MCPDeclaredAction] = []
    for source in sources {
      try Task.checkCancellation()
      declarations += try await source.mcpDeclarations()
    }
    try Task.checkCancellation()
    try self.init(declarations)
  }

  public init(_ actions: [MCPDeclaredAction]) throws {
    var indexed: [String: MCPDeclaredAction] = [:]
    let sorted = actions.sorted { $0.tool.name < $1.tool.name }
    for action in sorted {
      guard indexed.updateValue(action, forKey: action.tool.name) == nil else {
        throw MCPDeclarationError.duplicateName(action.tool.name)
      }
    }
    self.actions = indexed
    ordered = sorted
  }

  /// Availability predicates must be independent, read-only observations.
  /// Bound parallelism and restore catalog order before exposing any result.
  public func available() async throws -> [MCPDeclaredAction] {
    try await withThrowingTaskGroup(of: (Int, Bool).self) { group in
      var flags = Array(repeating: false, count: ordered.count)
      var next = 0
      func start(_ index: Int) {
        group.addTask {
          try Task.checkCancellation()
          return (index, await ordered[index].isAvailable)
        }
      }
      while next < min(8, ordered.count) {
        start(next)
        next += 1
      }
      while let (index, visible) = try await group.next() {
        flags[index] = visible
        if next < ordered.count {
          start(next)
          next += 1
        }
      }
      try Task.checkCancellation()
      return ordered.indices.compactMap { flags[$0] ? ordered[$0] : nil }
    }
  }

  /// Host policy runs on the authenticated request. Install atomically so
  /// duplicate handlers cannot leave a partially replaced resolver.
  public func install(
    on builder: inout MCPServerBuilder,
    ledger: MCPCommandLedger = MCPCommandLedger(),
    visible: @escaping @Sendable (MCPDeclaredAction, MCPRequestContext) async throws -> Bool,
    authorize:
      @escaping @Sendable (MCPDeclaredAction, MCPCallToolParams, MCPRequestContext) async throws ->
      MCPAccess
  ) throws {
    var candidate = builder
    candidate.setToolResolver { name, context in
      guard let action = actions[name], try await visible(action, context), await action.isAvailable
      else { return nil }
      return action.tool
    }
    try candidate.register(MCPStandardMethods.listTools) { params, context in
      guard params.cursor == nil else { throw MCPRPCError.invalidParams }
      var tools: [MCPTool] = []
      for action in ordered {
        try Task.checkCancellation()
        if try await visible(action, context), await action.isAvailable {
          tools.append(action.tool)
        }
      }
      return MCPListToolsResult(tools: tools)
    }
    try candidate.register(MCPStandardMethods.callTool) { params, context in
      guard let action = actions[params.name], params.inputResponses.isEmpty,
        params.requestState == nil,
        try await visible(action, context), await action.isAvailable
      else { throw MCPRPCError.invalidParams }
      switch (action.kind, try await authorize(action, params, context)) {
      case (.readOnly, .read): break
      case (.mutation, .write(let id)):
        do { try await ledger.claim(id) } catch is MCPCommandLedger.Failure {
          return try MCPCallToolResult(
            content: [.text(.init(text: "Command not admitted. Check its original outcome."))],
            isError: true)
        }
      default: throw MCPRPCError.invalidParams
      }
      do {
        let result = try await action.call(arguments: .object(params.arguments))
        let text = String(decoding: try result.encoded(), as: UTF8.self)
        return try MCPCallToolResult(content: [.text(.init(text: text))], structuredContent: result)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        return try MCPCallToolResult(
          content: [.text(.init(text: "Action outcome could not be verified."))], isError: true)
      }
    }
    builder = candidate
  }
}
