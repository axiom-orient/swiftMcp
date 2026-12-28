#if canImport(AppIntents) && canImport(SwiftUI)
  import AppIntents
  import Foundation
  import MCPAppIntents
  import MCPControls
  import SwiftUI
  import Testing

  @MCPIntent(.readOnly, description: "Read a label.")
  private struct LabelIntent: AppIntent {
    static let title: LocalizedStringResource = "Read label"
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    @Parameter(title: "Label") var label: String
    init() {}
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
      .result(value: label)
    }
  }

  @Test func appIntentUsesTypedValue() async throws {
    let catalog = try await MCPDeclaredTools(sources: [MCPIntentSource([LabelIntent.self])])
    let action = try #require(try await catalog.available().first)
    #expect(
      try await action.call(arguments: .object(["label": .string("hello")])) == .string("hello"))
  }

  @MainActor
  @Test func controlsRecheckAndReadBack() async throws {
    @MainActor final class State {
      var revision: String? = "first"
      var flag = false
      var clicks = 0
      var writes = 0
    }
    let state = State()
    let toggle = MCPControl(
      "setFlag", description: "Set flag",
      binding: Binding(
        get: { state.flag },
        set: {
          state.writes += 1
          state.flag = $0
        }),
      revision: { state.revision })
    let action = try #require(try await toggle.mcpActions().first)
    let input = MCPJSONValue.object(["revision": .string("first"), "value": .bool(true)])
    #expect(try await action.call(arguments: input) == .bool(true))
    await #expect(throws: MCPDeclarationError.self) { try await action.call(arguments: input) }
    #expect(state.writes == 1)
    let button = MCPControl(
      "openPanel", description: "Open the panel",
      revision: { state.revision }, activate: { state.clicks += 1 }, verified: { state.clicks == 1 }
    )
    let click = try #require(try await button.mcpActions().first)
    state.revision = "second"
    await #expect(throws: MCPDeclarationError.self) {
      try await click.call(arguments: .object(["revision": .string("first")]))
    }
    #expect(state.clicks == 0)
    let current = try #require(try await button.mcpActions().first)
    _ = try await current.call(arguments: .object(["revision": .string("second")]))
    #expect(state.clicks == 1)
  }
#endif
