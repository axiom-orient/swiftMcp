import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

private struct Invalid: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func attribute(_ list: AttributeListSyntax, _ names: Set<String>) -> AttributeSyntax? {
  list.compactMap { $0.as(AttributeSyntax.self) }.first {
    names.contains(String($0.attributeName.trimmedDescription.split(separator: ".").last ?? ""))
  }
}

private func options(_ node: AttributeSyntax, fallback: String) throws -> (
  String, String, String
) {
  guard let args = node.arguments?.as(LabeledExprListSyntax.self),
    let kind = args.first?.expression
      .trimmedDescription,
    [".readOnly", ".mutation"].contains(kind),
    let description = args.first(where: { $0.label?.text == "description" })?.expression
      .trimmedDescription
  else { throw Invalid("Declare .readOnly or .mutation and a description.") }
  return (
    kind, description,
    args.first(where: { $0.label?.text == "name" })?.expression.trimmedDescription
      ?? String(reflecting: fallback)
  )
}

private func condition(_ node: AttributeSyntax) throws -> String? {
  guard let args = node.arguments?.as(LabeledExprListSyntax.self),
    let expression = args.first(where: { $0.label?.text == "availableWhen" })?.expression
  else { return nil }
  guard let literal = expression.as(StringLiteralExprSyntax.self), literal.segments.count == 1,
    let name = literal.segments.first?.as(StringSegmentSyntax.self)?.content.text,
    name.first?.isLetter == true, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
  else { throw Invalid("availableWhen must name a zero-argument instance method.") }
  return name
}

private struct Field {
  let name: String
  let type: String
  var optional: Bool {
    type.hasSuffix("?") || type.hasPrefix("Optional<") || type.hasPrefix("Swift.Optional<")
  }
}

private func fields(_ declaration: some DeclGroupSyntax, intent: Bool) throws -> [Field] {
  var result: [Field] = []
  for member in declaration.memberBlock.members {
    guard let variable = member.decl.as(VariableDeclSyntax.self),
      !variable.modifiers.contains(where: { ["static", "class"].contains($0.name.text) }),
      !intent || attribute(variable.attributes, ["Parameter"]) != nil
    else { continue }
    for binding in variable.bindings where binding.accessorBlock == nil {
      guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
        let type = binding.typeAnnotation?.type.trimmedDescription
      else {
        throw Invalid("Stored properties require explicit types.")
      }
      result.append(Field(name: name, type: type))
    }
  }
  return result
}

private func schema(_ fields: [Field], intent: Bool = false) -> String {
  let properties = fields.map {
    let value = intent ? "MCPIntentBridge.schema(\($0.type).self)" : "\($0.type).self.mcpSchema"
    return "\(String(reflecting: $0.name)): \(value)"
  }.joined(separator: ", ")
  let required = fields.filter { !$0.optional }.map { String(reflecting: $0.name) }.joined(
    separator: ", ")
  return
    "MCPDeclarationSchema.object(properties: [\(properties.isEmpty ? ":" : properties)], required: [\(required)])"
}

public struct MCPActionMacro: PeerMacro {
  public static func expansion(
    of node: AttributeSyntax, providingPeersOf declaration: some DeclSyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    guard let function = declaration.as(FunctionDeclSyntax.self),
      !function.modifiers.contains(where: {
        ["static", "class", "mutating"].contains($0.name.text)
      }),
      function.signature.effectSpecifiers?.throwsClause?.throwsSpecifier.text != "rethrows"
    else { throw Invalid("Use an instance method without mutating or rethrows.") }
    let name = function.name.text
    let (kind, description, toolName) = try options(node, fallback: name)
    var params: [Field] = []
    var labels: [String] = []
    for param in function.signature.parameterClause.parameters {
      let label = param.firstName.text
      let local = param.secondName?.text ?? label
      if let value = param.defaultValue?.value, !value.is(NilLiteralExprSyntax.self) {
        throw Invalid("Only nil defaults can be represented by omitted fields.")
      }
      guard local != "_", param.ellipsis == nil, param.modifiers.isEmpty,
        !param.type.is(AttributedTypeSyntax.self)
      else { throw Invalid("Use named value parameters.") }
      params.append(Field(name: local, type: param.type.trimmedDescription))
      labels.append(label)
    }
    guard Set(params.map(\.name)).count == params.count else {
      throw Invalid("Duplicate parameter name.")
    }
    let decode = params.enumerated().map { index, field in
      "let input\(index): \(field.type) = try MCPValueCodec.decode(\(field.type).self, key: \(String(reflecting: field.name)), from: arguments)"
    }.joined(separator: "\n")
    let arguments = labels.enumerated().map { index, label in
      label == "_" ? "input\(index)" : "\(label): input\(index)"
    }.joined(separator: ", ")
    let prefix = function.signature.effectSpecifiers?.throwsClause == nil ? "await " : "try await "
    let invoke = prefix + "self.\(name)(\(arguments))"
    let resultType = function.signature.returnClause?.type.trimmedDescription ?? "Void"
    let call =
      resultType == "Void" || resultType == "()"
      ? "\(invoke)\nreturn .null"
      : "let result = \(invoke)\nreturn try MCPValueCodec.encode(result)"
    let available = try condition(node).map { ", available: { await self.\($0)() }" } ?? ""
    return [
      DeclSyntax(
        stringLiteral: """
          nonisolated func __mcpAction_\(name)() throws -> MCPDeclaredAction {
            try MCPDeclaredAction(name: \(toolName), description: \(description), kind: \(kind), schema: \(schema(params))\(available)) { arguments in
              \(decode)
              \(call)
            }
          }
          """)
    ]
  }
}

public struct MCPEntryMacro: MemberMacro, ExtensionMacro {
  private static func actions(_ declaration: some DeclGroupSyntax) -> [(String, AttributeSyntax)] {
    declaration.memberBlock.members.compactMap { member in
      guard let function = member.decl.as(FunctionDeclSyntax.self),
        let attr = attribute(function.attributes, ["MCPAction"])
      else { return nil }
      return (function.name.text, attr)
    }
  }

  public static func expansion(
    of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax,
    conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    let methods = actions(declaration)
    guard !methods.isEmpty, Set(methods.map { $0.0 }).count == methods.count else {
      throw Invalid("An entry needs uniquely named @MCPAction methods.")
    }
    let calls = methods.map { "try __mcpAction_\($0.0)()" }.joined(separator: ", ")
    return [
      DeclSyntax(
        stringLiteral: """
          public nonisolated func mcpDeclarations() async throws -> [MCPDeclaredAction] {
            [\(calls)]
          }
          """)
    ]
  }

  public static func expansion(
    of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax,
    providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
    in context: some MacroExpansionContext
  ) throws -> [ExtensionDeclSyntax] {
    return [try ExtensionDeclSyntax("extension \(type): MCPActionSource {}")]
  }
}

public struct MCPEntityMacro: MemberMacro, ExtensionMacro {
  public static func expansion(
    of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax,
    conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    if let enumeration = declaration.as(EnumDeclSyntax.self) {
      guard
        enumeration.inheritanceClause?.inheritedTypes.contains(where: {
          $0.type.trimmedDescription == "String"
        }) == true
      else { throw Invalid("Use a String raw value for a MCP enum.") }
      var cases: [String] = []
      for member in enumeration.memberBlock.members {
        guard let item = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
        for element in item.elements {
          guard element.parameterClause == nil else {
            throw Invalid("Associated values are unsupported.")
          }
          cases.append("Self.\(element.name.trimmedDescription).rawValue")
        }
      }
      guard !cases.isEmpty else { throw Invalid("An enum needs at least one case.") }
      return [
        DeclSyntax(
          stringLiteral: """
            public static var mcpSchema: MCPJSONValue {
              .object(["type": .string("string"), "enum": .array([\(cases.joined(separator: ", "))].map(MCPJSONValue.string))])
            }
            """)
      ]
    }
    guard declaration.is(StructDeclSyntax.self) else {
      throw Invalid("Use a value struct or String enum for @MCPEntity.")
    }
    return [
      DeclSyntax(
        stringLiteral:
          "public static var mcpSchema: MCPJSONValue { \(schema(try fields(declaration, intent: false))) }"
      )
    ]
  }

  public static func expansion(
    of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax,
    providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
    in context: some MacroExpansionContext
  ) throws -> [ExtensionDeclSyntax] {
    return [try ExtensionDeclSyntax("extension \(type): MCPValue {}")]
  }
}

public struct MCPIntentMacro: MemberMacro, ExtensionMacro {
  public static func expansion(
    of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax,
    conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    do {
      guard
        let type = declaration.as(StructDeclSyntax.self)?.name.text
          ?? declaration.as(ClassDeclSyntax.self)?.name.text
      else { throw Invalid("Use a struct or class App Intent.") }
      let (kind, description, name) = try options(node, fallback: type)
      let params = try fields(declaration, intent: true)
      let assignments = params.map {
        "intent.\($0.name) = try await MCPIntentBridge.decode(\($0.type).self, key: \(String(reflecting: $0.name)), from: arguments)"
      }.joined(separator: "\n")
      return [
        DeclSyntax(
          stringLiteral: """
            public static func mcpIntentAction() throws -> MCPDeclaredAction {
              try MCPIntentBridge.check(Self.self)
              return try MCPDeclaredAction(name: \(name), description: \(description), kind: \(kind), schema: \(schema(params, intent: true))) { arguments in
                try MCPIntentBridge.check(\(type).self)
                let intent = Self()
                \(assignments)
                return try await MCPIntentBridge.perform(intent)
              }
            }
            """)
      ]
    }
  }

  public static func expansion(
    of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax,
    providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
    in context: some MacroExpansionContext
  ) throws -> [ExtensionDeclSyntax] {
    return [try ExtensionDeclSyntax("extension \(type): MCPIntentDeclaration {}")]
  }
}

@main struct MCPPlugin: CompilerPlugin {
  let providingMacros: [any Macro.Type] = [
    MCPActionMacro.self, MCPEntityMacro.self, MCPEntryMacro.self, MCPIntentMacro.self,
  ]
}
