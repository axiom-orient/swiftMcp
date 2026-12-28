// swift-tools-version: 6.4

import CompilerPluginSupport
import PackageDescription

let strictSwiftSettings: [SwiftSetting] = [
  .swiftLanguageMode(.v6)
]

let package = Package(
  name: "SwiftMCP",
  platforms: [
    .macOS(.v13),
    .iOS(.v16),
  ],
  products: [
    .library(name: "MCP", targets: ["MCP"]),
    .library(name: "MCPTasks", targets: ["MCPTasks"]),
    .library(name: "MCPHTTPClient", targets: ["MCPHTTPClient"]),
    .library(name: "MCPHTTPServer", targets: ["MCPHTTPServer"]),
    .library(name: "MCPStdioShared", targets: ["MCPStdioShared"]),
    .library(name: "MCPStdioClient", targets: ["MCPStdioClient"]),
    .library(name: "MCPStdioServer", targets: ["MCPStdioServer"]),
    .library(name: "MCPDeclarations", targets: ["MCPDeclarations"]),
    .library(name: "MCPControls", targets: ["MCPControls"]),
    .library(name: "MCPAppIntents", targets: ["MCPAppIntents"]),
    .executable(name: "mcp-conformance-client", targets: ["MCPConformanceClient"]),
    .executable(name: "mcp-conformance-server", targets: ["MCPConformanceServer"]),
  ],
  dependencies: [
    .package(url: "https://github.com/swiftlang/swift-syntax.git", "603.0.2"..<"605.0.0")
  ],
  targets: [
    .target(name: "MCP", swiftSettings: strictSwiftSettings),
    .target(name: "MCPTasks", dependencies: ["MCP"], swiftSettings: strictSwiftSettings),
    .target(name: "MCPHTTPShared", dependencies: ["MCP"], swiftSettings: strictSwiftSettings),
    .target(
      name: "MCPHTTPClient", dependencies: ["MCP", "MCPHTTPShared"],
      swiftSettings: strictSwiftSettings),
    .target(
      name: "MCPHTTPServer", dependencies: ["MCP", "MCPHTTPShared"],
      swiftSettings: strictSwiftSettings),
    .target(name: "MCPStdioShared", dependencies: ["MCP"], swiftSettings: strictSwiftSettings),
    .target(
      name: "MCPStdioClient", dependencies: ["MCP", "MCPStdioShared"],
      swiftSettings: strictSwiftSettings),
    .target(
      name: "MCPStdioServer", dependencies: ["MCP", "MCPStdioShared"],
      swiftSettings: strictSwiftSettings),
    .macro(
      name: "MCPDeclarationMacros",
      dependencies: [
        .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
        .product(name: "SwiftSyntax", package: "swift-syntax"),
        .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
        .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
      ], swiftSettings: strictSwiftSettings),
    .target(
      name: "MCPDeclarations", dependencies: ["MCP", "MCPDeclarationMacros"],
      swiftSettings: strictSwiftSettings),
    .target(
      name: "MCPControls", dependencies: ["MCPDeclarations"], swiftSettings: strictSwiftSettings),
    .target(
      name: "MCPAppIntents", dependencies: ["MCPDeclarations", "MCPDeclarationMacros"],
      swiftSettings: strictSwiftSettings),
    .executableTarget(
      name: "MCPConformanceClient", dependencies: ["MCP", "MCPHTTPClient", "MCPStdioClient"],
      swiftSettings: strictSwiftSettings),
    .executableTarget(
      name: "MCPConformanceServer",
      dependencies: ["MCP", "MCPHTTPServer", "MCPStdioServer"],
      swiftSettings: strictSwiftSettings),
    .testTarget(
      name: "MCPDeclarationsTests",
      dependencies: ["MCPDeclarations", "MCPAppIntents", "MCPControls"],
      swiftSettings: strictSwiftSettings),
    .testTarget(name: "MCPTests", dependencies: ["MCP"], swiftSettings: strictSwiftSettings),
    .testTarget(
      name: "MCPTasksTests",
      dependencies: ["MCP", "MCPTasks", "MCPHTTPClient", "MCPHTTPServer"],
      swiftSettings: strictSwiftSettings),
    .testTarget(
      name: "MCPHTTPTests", dependencies: ["MCP", "MCPHTTPClient", "MCPHTTPServer"],
      swiftSettings: strictSwiftSettings),
    .testTarget(
      name: "MCPStdioTests", dependencies: ["MCP", "MCPStdioClient", "MCPStdioServer"],
      swiftSettings: strictSwiftSettings),
    .testTarget(
      name: "MCPIntegrationTests",
      dependencies: [
        "MCP", "MCPHTTPClient", "MCPHTTPServer", "MCPStdioClient", "MCPStdioServer",
      ], swiftSettings: strictSwiftSettings),
    .testTarget(
      name: "MCPProductImportTests",
      dependencies: ["MCPHTTPClient", "MCPStdioClient", "MCPTasks"],
      swiftSettings: strictSwiftSettings),
    .testTarget(
      name: "MCPServerProductImportTests", dependencies: ["MCPHTTPServer", "MCPStdioServer"],
      swiftSettings: strictSwiftSettings),
  ],
  swiftLanguageModes: [.v6]
)
