import MCPDeclarations
import Testing

@MCPEntity
private struct Note: Codable {
  let text: String
  let revision: Int
}

@MCPEntity
private enum Scope: String, Codable { case all, saved }

@MCPEntry
private actor Notes {
  private var note = Note(text: "before", revision: 1)
  private func canSave() -> Bool { note.revision < 2 }

  @MCPAction(.readOnly, description: "Read note.")
  func read(scope: Scope? = nil) -> Note { note }

  @MCPAction(.mutation, description: "Save note.", availableWhen: "canSave")
  func save(text: String, revision: Int) throws -> Note {
    guard note.revision == revision else { throw MCPDeclarationError.invalidArguments }
    note = Note(text: text, revision: revision + 1)
    return note
  }
}

@Test func declarationsValidateAndRefresh() async throws {
  let notes = Notes()
  let actions = try await notes.mcpActions()
  let save = try #require(actions.first { $0.tool.name == "save" })
  #expect(save.kind == .mutation)
  do {
    _ = try await save.call(arguments: .object(["text": .integer(9), "revision": .integer(1)]))
    Issue.record("Invalid input was accepted")
  } catch {}
  let result = try await save.call(
    arguments: .object(["text": .string("after"), "revision": .integer(1)]))
  #expect(result.objectValue?["text"] == .string("after"))
  #expect(try await notes.mcpActions().map(\.tool.name) == ["read"])
  do {
    _ = try await save.call(
      arguments: .object(["text": .string("again"), "revision": .integer(2)]))
    Issue.record("Stale action was accepted")
  } catch {}
}

@Test func declaredServerUsesRequestAuthorization() async throws {
  let notes = Notes()
  let tools = try MCPDeclaredTools(await notes.mcpActions())
  var builder = try MCPServerBuilder(implementation: MCPImplementation(name: "test", version: "1"))
  try tools.install(
    on: &builder, visible: { _, context in context.authorization.subject != nil },
    authorize: { action, _, _ in action.kind == .readOnly ? .read : .denied })
  let server = try builder.build()
  let configuration = try MCPClientConfiguration(
    implementation: MCPImplementation(name: "client", version: "1"),
    capabilities: MCPClientCapabilities())
  let anonymous = try MCPClient(
    transport: MCPInMemoryClientTransport(server: server), configuration: configuration)
  #expect(try await anonymous.listTools().tools.isEmpty)
  let client = try MCPClient(
    transport: MCPInMemoryClientTransport(
      server: server,
      authorization: MCPAuthorizationContext(subject: "user")), configuration: configuration)
  #expect(try await client.listTools().tools.count == 2)
  let result = try await client.callTool(MCPCallToolParams(name: "read"))
  #expect(result.structuredContent?.objectValue?["text"] == .string("before"))
  do {
    _ = try await client.callTool(
      MCPCallToolParams(name: "save", arguments: ["text": .string("bad"), "revision": .integer(1)]))
    Issue.record("Unauthorized mutation was accepted")
  } catch {}
}

@Test func concurrentCommandsPreserveOneAdmission() async throws {
  let ledger = MCPCommandLedger(capacity: 1)
  let id = try MCPCommandID(scope: "account/window", key: "save-1")
  let admitted = await withTaskGroup(of: Bool.self) { group in
    for _ in 0..<100 {
      group.addTask {
        do {
          try await ledger.claim(id)
          return true
        } catch { return false }
      }
    }
    var count = 0
    for await success in group where success { count += 1 }
    return count
  }
  #expect(admitted == 1)
  await #expect(throws: MCPCommandLedger.Failure.full) {
    try await ledger.claim(MCPCommandID(scope: "account/window", key: "save-2"))
  }
  await #expect(throws: MCPCommandLedger.Failure.duplicate) { try await ledger.claim(id) }
}

@Test func catalogSortsAndRejectsCollisions() async throws {
  let actions = try await Notes().mcpActions()
  let tools = try MCPDeclaredTools(Array(actions.reversed()))
  #expect(try await tools.available().map(\.tool.name) == ["read", "save"])
  #expect(throws: MCPDeclarationError.self) { try MCPDeclaredTools(actions + actions) }
}

@Test func sameCommandAcrossDistinctRequestsRunsOnce() async throws {
  actor Destination {
    private(set) var count = 0
    func write() -> MCPJSONValue {
      count += 1
      return .integer(count)
    }
  }
  let target = Destination()
  let save = try MCPDeclaredAction(
    name: "commit", description: "Write once", kind: .mutation,
    schema: MCPDeclarationSchema.object(properties: [:], required: [])
  ) { _ in await target.write() }
  let key = try MCPCommandID(scope: "workspace", key: "approved-operation")
  var builder = try MCPServerBuilder(
    implementation: MCPImplementation(name: "server", version: "1"))
  try MCPDeclaredTools([save]).install(
    on: &builder, visible: { _, _ in true },
    authorize: { _, _, _ in .write(key) })
  let client = try MCPClient(
    transport: MCPInMemoryClientTransport(server: builder.build()),
    configuration: MCPClientConfiguration(
      implementation: MCPImplementation(name: "client", version: "1"),
      capabilities: MCPClientCapabilities()))
  _ = try await client.listTools()
  async let a = client.callTool(MCPCallToolParams(name: "commit"))
  async let b = client.callTool(MCPCallToolParams(name: "commit"))
  let results = try await [a, b]
  #expect(results.filter { $0.isError }.count == 1)
  #expect(results.first { !$0.isError }?.structuredContent == .integer(1))
  #expect(await target.count == 1)
}
