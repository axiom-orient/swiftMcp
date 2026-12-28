# Unresolved external constraints

These items are intentionally not hidden behind fallback behavior.

The historical Xcode adapter has been removed. Recorded wire traces describe prior versions only.

## Official conformance runner and Tasks diagnostics

The official `modelcontextprotocol/conformance` runner is available, with requirements frozen for
the `2026-07-28` specification. Its Tasks scenarios are currently unscored requirements, and
upstream issue #424 can report false wire-schema failures for a valid `resultType: "task"` response.
SwiftMCP treats that runner as a useful diagnostic input, not as a passed qualification. See [current comparison](ModernMCP.md) for the limited runner scenarios exercised.

## Tasks schema lower-bound interpretation

The stable `modelcontextprotocol/ext-tasks` `2026-07-28` schema represents `taskId` as a string and
`ttlMs` / `pollIntervalMs` as safe integers without `minLength` or `minimum: 0` constraints. SwiftMCP
rejects empty task IDs because they cannot provide a valid lifecycle or HTTP `Mcp-Name` routing key,
but its millisecond model accepts every mathematical integer in the inclusive JSON safe range
`-9007199254740991...9007199254740991`, including negative values. A host may reject negative
producer values as a local policy; that is not a protocol-level MUST enforced by this SDK.
