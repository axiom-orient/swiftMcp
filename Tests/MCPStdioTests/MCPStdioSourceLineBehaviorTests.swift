@preconcurrency import Foundation
import XCTest

@testable import MCP
@testable import MCPStdioClient
@testable import MCPStdioServer
@testable import MCPStdioShared

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

private final class StdioTestPipe: @unchecked Sendable {
  let read: FileHandle
  let write: FileHandle

  init() {
    let pipe = Pipe()
    read = pipe.fileHandleForReading
    write = pipe.fileHandleForWriting
  }
}

private final class StdioLifecycleCapture: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [MCPStdioClientTerminalEvent] = []
  private var diagnostics: [String] = []
  private var progress: [Double] = []
  private weak var transport: MCPStdioClientTransport?

  @discardableResult func record(_ event: MCPStdioClientTerminalEvent) -> Int {
    lock.lock()
    defer { lock.unlock() }
    events.append(event)
    return events.count
  }

  func recordDiagnostic(_ line: String) {
    lock.lock()
    defer { lock.unlock() }
    diagnostics.append(line)
  }

  func snapshot() -> [MCPStdioClientTerminalEvent] {
    lock.lock()
    defer { lock.unlock() }
    return events
  }

  func diagnosticSnapshot() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return diagnostics
  }

  func recordProgress(_ value: Double) {
    lock.lock()
    defer { lock.unlock() }
    progress.append(value)
  }

  func progressSnapshot() -> [Double] {
    lock.lock()
    defer { lock.unlock() }
    return progress
  }

  func observe(_ transport: MCPStdioClientTransport) {
    lock.lock()
    defer { lock.unlock() }
    self.transport = transport
  }

  func observedTransport() -> MCPStdioClientTransport? {
    lock.lock()
    defer { lock.unlock() }
    return transport
  }
}

final class MCPStdioSourceLineBehaviorTests: XCTestCase {
  private func lifecycleRoot() throws -> URL {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let directory = repository.appendingPathComponent("tmp", isDirectory: true)
      .appendingPathComponent("MCPStdioLifecycle-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return directory
  }

  private func withLifecycleTransport(
    _ configuration: MCPStdioClientConfiguration,
    operation: (MCPStdioClientTransport) async throws -> Void
  ) async throws {
    let transport = MCPStdioClientTransport(configuration: configuration)
    do {
      try await operation(transport)
    } catch {
      await transport.shutdown()
      throw error
    }
    await transport.shutdown()
  }

  private func expectClosed(_ transport: MCPStdioClientTransport, id: Int64 = 2) async throws {
    do {
      _ = try await transport.open(try request(id: id))
      XCTFail("a terminal single-launch lease must not start another child")
    } catch {
      XCTAssertEqual(error as? MCPStdioError, .processNotRunning)
    }
  }

  func testSingleLaunchIdleExitNotifiesWithoutAnotherOpenAndNeverRespawns() async throws {
    let root = try lifecycleRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let pidFile = root.appendingPathComponent("child.pids")
    let capture = StdioLifecycleCapture()
    let terminal = expectation(description: "idle child exit was observed without another request")
    let script = #"""
      printf '%s\n' "$$" >> "$1"
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","ok":true}}'
      exit 23
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", script, "stdio-lifecycle", pidFile.path],
      restartPolicy: .singleLaunch,
      terminalHandler: { if capture.record($0) == 1 { terminal.fulfill() } })
    try await withLifecycleTransport(configuration) { transport in
      let exchange = try await transport.open(try request(id: 1))
      let frames = try await collectMCPStdioTestFrames(from: exchange.frames)
      XCTAssertEqual(frames.count, 1)
      await fulfillment(of: [terminal], timeout: 2)
      let event = try XCTUnwrap(capture.snapshot().first)
      XCTAssertGreaterThan(event.generation, 0)
      switch event.reason {
      case .processExited(let status): XCTAssertEqual(status, 23)
      case .outputClosed: break  // EOF may win the terminal observation race.
      default: XCTFail("unexpected idle terminal reason: \(event.reason)")
      }
      try await expectClosed(transport)
      await transport.shutdown()
      await transport.shutdown()
      XCTAssertEqual(capture.snapshot().count, 1)
      let starts = try String(contentsOf: pidFile, encoding: .utf8).split(
        whereSeparator: \.isWhitespace)
      XCTAssertEqual(starts.count, 1)
    }
  }

  func testSingleLaunchFailedRunConsumesAttempt() async throws {
    let root = try lifecycleRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = StdioLifecycleCapture()
    let configuration = try MCPStdioClientConfiguration(
      executableURL: root.appendingPathComponent("missing-executable"),
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      do {
        _ = try await transport.open(try request(id: 1))
        XCTFail("a missing executable cannot launch")
      } catch {
        guard let stdioError = error as? MCPStdioError, case .io = stdioError else {
          return XCTFail("unexpected launch error: \(error)")
        }
      }
      XCTAssertEqual(capture.snapshot().map(\.reason), [.launchFailed])
      XCTAssertEqual(capture.snapshot().first?.generation, 1)
      try await expectClosed(transport)
    }
    XCTAssertEqual(capture.snapshot().count, 1)
  }

  func testSingleLaunchOutputEOFWhileChildAliveIsTerminal() async throws {
    let capture = StdioLifecycleCapture()
    let terminal = expectation(description: "stdout closure retired a live child")
    let script = #"""
      IFS= read -r _
      exec 1>&-
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
      restartPolicy: .singleLaunch,
      terminalHandler: { if capture.record($0) == 1 { terminal.fulfill() } })
    try await withLifecycleTransport(configuration) { transport in
      let exchange = try await transport.open(try request(id: 1))
      do {
        _ = try await collectMCPStdioTestFrames(from: exchange.frames)
        XCTFail("an incomplete request must fail on stdout EOF")
      } catch {
        XCTAssertTrue(error is MCPStdioError)
      }
      await fulfillment(of: [terminal], timeout: 2)
      XCTAssertEqual(capture.snapshot().map(\.reason), [.outputClosed])
      try await expectClosed(transport)
    }
    XCTAssertEqual(capture.snapshot().count, 1)
  }

  func testSingleLaunchProtocolFailureIsTerminalAndNotifiesOnce() async throws {
    let capture = StdioLifecycleCapture()
    let script = #"""
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":999,"result":{"resultType":"complete"}}'
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      let exchange = try await transport.open(try request(id: 1))
      do {
        _ = try await collectMCPStdioTestFrames(from: exchange.frames)
        XCTFail("an unknown response ID must fail the pending request")
      } catch {
        XCTAssertTrue(error is MCPStdioError)
      }
      XCTAssertEqual(capture.snapshot().map(\.reason), [.protocolFailure])
      try await expectClosed(transport)
    }
    XCTAssertEqual(capture.snapshot().count, 1)
  }

  func testSingleLaunchExitDoesNotDropFinalResponse() async throws {
    let root = try lifecycleRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = StdioLifecycleCapture()
    let terminal = expectation(description: "the exiting child was observed")
    let payload = String(repeating: "x", count: 64 * 1_024) + " e\u{301} 원문"
    let response = String(
      decoding: try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": 1, "result": ["resultType": "complete", "payload": payload],
      ]), as: UTF8.self)
    let responseFile = root.appendingPathComponent("final-response.json")
    let originalResponse = Data((response + "\n").utf8)
    try originalResponse.write(to: responseFile)
    let script = #"""
      IFS= read -r _
      /bin/cat "$1"
      exit 0
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", script, "stdio-final-response", responseFile.path],
      restartPolicy: .singleLaunch,
      terminalHandler: { if capture.record($0) == 1 { terminal.fulfill() } })
    try await withLifecycleTransport(configuration) { transport in
      let exchange = try await transport.open(try request(id: 1))
      let frames = try await collectMCPStdioTestFrames(from: exchange.frames)
      guard frames.count == 1, case .result(let result) = frames[0] else {
        return XCTFail("process termination must not discard its final stdout response")
      }
      let received = try XCTUnwrap(result.value["payload"]?.stringValue)
      XCTAssertEqual(Data(received.utf8), Data(payload.utf8))
      XCTAssertEqual(try Data(contentsOf: responseFile), originalResponse)
      await fulfillment(of: [terminal], timeout: 2)
      XCTAssertEqual(capture.snapshot().count, 1)
      try await expectClosed(transport)
    }
  }

  func testSingleLaunchNormalExchangeCancellationKeepsChildAndDoesNotNotify() async throws {
    let capture = StdioLifecycleCapture()
    let script = #"""
      IFS= read -r _
      IFS= read -r cancellation
      case "$cancellation" in
        *'"method":"notifications/cancelled"'*) ;;
        *) exit 12 ;;
      esac
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete","ok":true}}'
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      let first = try await transport.open(try request(id: 1))
      try await first.cancel(reason: "one request only")
      do {
        _ = try await collectMCPStdioTestFrames(from: first.frames)
        XCTFail("cancelled request must finish locally")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      let second = try await transport.open(try request(id: 2))
      let frames = try await collectMCPStdioTestFrames(from: second.frames)
      XCTAssertEqual(frames.count, 1)
      XCTAssertTrue(capture.snapshot().isEmpty)
    }
    XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
  }

  func testSingleLaunchShutdownBeforeOpenIsIdempotentAndCannotLaunch() async throws {
    let capture = StdioLifecycleCapture()
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      await transport.shutdown()
      await transport.shutdown()
      try await expectClosed(transport, id: 1)
      XCTAssertEqual(capture.snapshot().map(\.generation), [0])
      XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
    }
    XCTAssertEqual(capture.snapshot().count, 1)
  }

  func testSingleLaunchCancellationBeforeOpenDoesNotConsumeLaunchAttempt() async throws {
    let capture = StdioLifecycleCapture()
    let script = #"""
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete","ok":true}}'
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      let firstRequest = try request(id: 1)
      let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await transport.open(firstRequest)
      }
      do {
        _ = try await cancelled.value
        XCTFail("prelaunch cancellation must stop admission")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      XCTAssertTrue(capture.snapshot().isEmpty)
      let second = try await transport.open(try request(id: 2))
      let frames = try await collectMCPStdioTestFrames(from: second.frames)
      XCTAssertEqual(frames.count, 1)
      XCTAssertTrue(capture.snapshot().isEmpty)
    }
    XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
  }

  func testSingleLaunchCancelledPartialWriteIsTerminal() async throws {
    let root = try lifecycleRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let pidFile = root.appendingPathComponent("child.pid")
    let fifo = root.appendingPathComponent("blocked.fifo")
    XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
    let capture = StdioLifecycleCapture()
    let script = #"""
      printf '%s\n' "$$" > "$1"
      IFS= read -r _ < "$2"
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", script, "stdio-blocked-write", pidFile.path, fifo.path],
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      let largeRequest = try oversizedRequest(id: 1)
      let openTask = Task { try await transport.open(largeRequest) }
      guard await childPIDs(at: pidFile, count: 1) != nil else {
        openTask.cancel()
        _ = await openTask.result
        return XCTFail("the blocked child did not start")
      }
      openTask.cancel()
      do {
        _ = try await openTask.value
        XCTFail("a cancelled partial write must fail")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      XCTAssertEqual(capture.snapshot().map(\.reason), [.cancelledWrite])
      try await expectClosed(transport)
    }
    XCTAssertEqual(capture.snapshot().count, 1)
  }

  func testDiscardStderrNeverDecodesOrReportsUntrustedBytes() async throws {
    let capture = StdioLifecycleCapture()
    let script = #"""
      printf 'synthetic-secret-marker\n' >&2
      printf '\377\376' >&2
      /bin/dd if=/dev/zero bs=4096 count=512 >&2 2>/dev/null
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","ok":true}}'
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
      limits: MCPStdioLimits(maximumFrameBytes: 1_024, readChunkBytes: 64),
      diagnosticHandler: { capture.recordDiagnostic($0) }, restartPolicy: .singleLaunch,
      terminalHandler: { capture.record($0) }, stderrPolicy: .discard)
    try await withLifecycleTransport(configuration) { transport in
      let exchange = try await transport.open(try request(id: 1))
      let frames = try await collectMCPStdioTestFrames(from: exchange.frames)
      XCTAssertEqual(frames.count, 1)
      XCTAssertTrue(capture.diagnosticSnapshot().isEmpty)
      XCTAssertTrue(capture.snapshot().isEmpty)
    }
    XCTAssertTrue(capture.diagnosticSnapshot().isEmpty)
    XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
  }

  func testTerminalHandlerMayScheduleShutdownWithoutDeadlock() async throws {
    let capture = StdioLifecycleCapture()
    let closed = expectation(description: "terminal observer asynchronously drained shutdown")
    let script = #"""
      IFS= read -r _
      exec 1>&-
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
      restartPolicy: .singleLaunch,
      terminalHandler: { event in
        if capture.record(event) == 1, let transport = capture.observedTransport() {
          Task {
            await transport.shutdown()
            closed.fulfill()
          }
        }
      })
    try await withLifecycleTransport(configuration) { transport in
      capture.observe(transport)
      let exchange = try await transport.open(try request(id: 1))
      do {
        _ = try await collectMCPStdioTestFrames(from: exchange.frames)
        XCTFail("stdout closure must fail the pending request")
      } catch {
        XCTAssertTrue(error is MCPStdioError)
      }
      await fulfillment(of: [closed], timeout: 2)
      XCTAssertEqual(capture.snapshot().count, 1)
    }
  }

  func testLifecycleOptionsPreserveTheirExistingDefaults() throws {
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"))
    XCTAssertEqual(configuration.restartPolicy, .allowRestart)
    XCTAssertEqual(configuration.stderrPolicy, .diagnostics)
    XCTAssertNil(configuration.terminalHandler)
  }

  func testDefaultRestartTerminalEventsKeepTheirExactGeneration() async throws {
    let root = try lifecycleRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let marker = root.appendingPathComponent("first-launch")
    let pids = root.appendingPathComponent("children.pids")
    let capture = StdioLifecycleCapture()
    let script = #"""
      printf '%s\n' "$$" >> "$2"
      IFS= read -r _
      if [ ! -f "$1" ]; then
        : > "$1"
        printf '%s\n' '{"jsonrpc":"2.0","id":999,"result":{"resultType":"complete"}}'
      else
        printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete"}}'
      fi
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", script, "stdio-default-restart", marker.path, pids.path],
      terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      let first = try await transport.open(try request(id: 1))
      do {
        _ = try await collectMCPStdioTestFrames(from: first.frames)
        XCTFail("the first malformed routing response must fail")
      } catch {
        XCTAssertTrue(error is MCPStdioError)
      }
      XCTAssertEqual(capture.snapshot().map(\.reason), [.protocolFailure])
      let second = try await transport.open(try request(id: 2))
      let frames = try await collectMCPStdioTestFrames(from: second.frames)
      guard frames.count == 1, case .result(let result) = frames[0] else {
        return XCTFail("default policy must still launch and serve the second generation")
      }
      XCTAssertEqual(result.id, MCPRequestID(2))
      XCTAssertEqual(capture.snapshot().count, 1)
      await transport.shutdown()
      let events = capture.snapshot()
      XCTAssertEqual(events.count, 2)
      XCTAssertEqual(events.last?.reason, .shutdown)
      if events.count == 2 { XCTAssertGreaterThan(events[1].generation, events[0].generation) }
      XCTAssertEqual(
        try String(contentsOf: pids, encoding: .utf8).split(whereSeparator: \.isWhitespace).count, 2
      )
    }
    XCTAssertEqual(capture.snapshot().count, 2)
  }

  func testRetiredExchangeCancellationCannotCancelReusedIDInNewGeneration() async throws {
    let root = try lifecycleRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fifo = root.appendingPathComponent("response.fifo")
    let pidFile = root.appendingPathComponent("children.pids")
    XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
    let responseGate = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    guard responseGate >= 0 else { return XCTFail("could not open the synthetic response gate") }
    defer { _ = close(responseGate) }
    let capture = StdioLifecycleCapture()
    let script = #"""
      printf '%s\n' "$$" >> "$2"
      IFS= read -r _
      IFS= read -r _ < "$1"
      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","current":true}}'
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", script, "stdio-generation-cancel", fifo.path, pidFile.path],
      terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      let retired = try await transport.open(try request(id: 1))
      guard await childPIDs(at: pidFile, count: 1) != nil else {
        return XCTFail("the first child must enter its fixture before shutdown")
      }
      await transport.shutdown()
      let current = try await transport.open(try request(id: 1))
      guard await childPIDs(at: pidFile, count: 2) != nil else {
        return XCTFail("default policy must start the second child")
      }
      try await retired.cancel(reason: "retired exchange only")
      let acknowledgement = Data("continue\n".utf8)
      let written = acknowledgement.withUnsafeBytes { bytes in
        write(responseGate, bytes.baseAddress, bytes.count)
      }
      XCTAssertEqual(written, acknowledgement.count)
      let frames = try await collectMCPStdioTestFrames(from: current.frames)
      guard frames.count == 1, case .result(let result) = frames[0] else {
        return XCTFail("an old cancellation must not retire the current reused request ID")
      }
      XCTAssertEqual(result.value["current"], .bool(true))
      XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
    }
    XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown, .shutdown])
  }

  func testDefaultRawLineBufferOverflowIsExplicitWithSmallFrames() async throws {
    try await assertRawLineOverflow(capacity: 256)
  }

  func testSmallRawLineBuffersFailExactlyAtTheirDeclaredCapacity() async throws {
    for capacity in [1, 4] { try await assertRawLineOverflow(capacity: capacity) }
  }

  private func assertRawLineOverflow(capacity: Int) async throws {
    let pipe = Pipe()
    defer { try? pipe.fileHandleForReading.close() }
    // The stream starts reading synchronously and its consumer remains stopped.
    // Small frames exercise the count cap without memory pressure.
    try pipe.fileHandleForWriting.write(
      contentsOf: Data(String(repeating: "{}\n", count: capacity + 1).utf8))
    try pipe.fileHandleForWriting.close()
    let limits = try MCPStdioLimits(maximumBufferedLines: capacity)
    let lines = MCPStdioIO.lines(from: pipe.fileHandleForReading, limits: limits)
    var received = 0
    do {
      for try await _ in lines { received += 1 }
      XCTFail("overflow must finish with an explicit error, never silent success")
    } catch {
      XCTAssertEqual(error as? MCPStdioError, .io("stdio line stream buffer overflow"))
    }
    XCTAssertEqual(received, capacity)

    let healthy = StdioTestPipe()
    defer { try? healthy.read.close() }
    try healthy.write.write(contentsOf: Data("healthy\n".utf8))
    try healthy.write.close()
    let unaffected = try await Self.collectLines(from: healthy.read, maximumBufferedLines: capacity)
    XCTAssertEqual(unaffected, [Data("healthy".utf8)])
  }

  func testCompletedExchangeCancellationCannotCancelReusedIDInSameGeneration() async throws {
    let root = try lifecycleRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fifo = root.appendingPathComponent("response.fifo")
    XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
    let responseGate = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    guard responseGate >= 0 else { return XCTFail("could not open the synthetic response gate") }
    defer { _ = close(responseGate) }
    let capture = StdioLifecycleCapture()
    let script = #"""
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","first":true}}'
      IFS= read -r _
      IFS= read -r _ < "$1"
      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","current":true}}'
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", script, "stdio-same-generation-cancel", fifo.path],
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) })
    try await withLifecycleTransport(configuration) { transport in
      let completed = try await transport.open(try request(id: 1))
      let first = try await collectMCPStdioTestFrames(from: completed.frames)
      guard first.count == 1, case .result(let previous) = first[0] else {
        return XCTFail("the first exchange must actually complete before ID reuse")
      }
      XCTAssertEqual(previous.value["first"], .bool(true))
      let current = try await transport.open(try request(id: 1))
      XCTAssertTrue(capture.snapshot().isEmpty)
      try await completed.cancel(reason: "already completed exchange only")
      let acknowledgement = Data("continue\n".utf8)
      let written = acknowledgement.withUnsafeBytes { bytes in
        write(responseGate, bytes.baseAddress, bytes.count)
      }
      XCTAssertEqual(written, acknowledgement.count)
      let frames = try await collectMCPStdioTestFrames(from: current.frames)
      guard frames.count == 1, case .result(let result) = frames[0] else {
        return XCTFail("the old handle must not cancel the live reused ID")
      }
      XCTAssertEqual(result.value["current"], .bool(true))
      XCTAssertTrue(capture.snapshot().isEmpty)
    }
    XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
  }

  func testDefaultParsedFrameOverflowDoesNotRetryAnAppliedSyntheticEffect() async throws {
    try await assertParsedFrameOverflow(capacity: 4_096, rawCapacity: 256, batchSize: 16)
  }

  func testSmallParsedFrameBuffersPreserveAnotherRequestAndNeverRetryAnEffect() async throws {
    for capacity in [1, 4] {
      try await assertParsedFrameOverflow(
        capacity: capacity, rawCapacity: 4, batchSize: min(capacity, 2))
    }
  }

  private func assertParsedFrameOverflow(capacity: Int, rawCapacity: Int, batchSize: Int)
    async throws
  {
    let root = try lifecycleRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let effects = root.appendingPathComponent("synthetic-effects.txt")
    let capture = StdioLifecycleCapture()
    let script = #"""
      IFS= read -r initial
      case "$initial" in
        *'"method":"tools/call"'*) ;;
        *) exit 12 ;;
      esac
      printf 'applied\n' >> "$1"
      count=0
      while [ "$count" -lt "$2" ]; do
        batch=0
        while [ "$batch" -lt "$3" ] && [ "$count" -lt "$2" ]; do
          count=$((count + 1))
          batch=$((batch + 1))
          printf '{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"bounded-fixture","progress":%s}}\n' "$count"
        done
        IFS= read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete"}}'
      done
      IFS= read -r _
      """#
    let configuration = try MCPStdioClientConfiguration(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: [
        "-c", script, "stdio-small-buffer-fixture", effects.path, String(capacity + 1),
        String(batchSize),
      ],
      limits: MCPStdioLimits(
        maximumFrameBytes: 1_024, readChunkBytes: 512, maximumBufferedLines: rawCapacity),
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) },
      maximumBufferedFrames: capacity)
    try await withLifecycleTransport(configuration) { transport in
      let metadata = try MCPRequestMetadata(
        clientCapabilities: MCPClientCapabilities(), progressToken: .string("bounded-fixture"))
      let invocation = try MCPWireRequest(
        id: MCPRequestID(1), method: "tools/call",
        params: metadata.inserting(into: ["name": .string("synthetic"), "arguments": .object([:])]))
      let held = try await transport.open(invocation)
      // Each response is ordered after its preceding progress batch on the same
      // stdout stream. These barriers prove capacity+1 frames were routed before
      // the held consumer starts, without sleeps or overflowing the raw reader.
      for _ in 0..<((capacity + batchSize) / batchSize) {
        let checkpoint = try await transport.open(try request(id: 2))
        let response = try await collectMCPStdioTestFrames(from: checkpoint.frames)
        XCTAssertEqual(response.count, 1)
      }
      var received = 0
      do {
        for try await _ in held.frames { received += 1 }
        XCTFail("parsed frame overflow must be an explicit request failure")
      } catch {
        XCTAssertEqual(error as? MCPStdioError, .io("request frame buffer overflow"))
      }
      XCTAssertEqual(received, capacity)
      XCTAssertEqual(try String(contentsOf: effects, encoding: .utf8), "applied\n")
      // Per-exchange overflow does not terminate the otherwise live channel.
      XCTAssertTrue(capture.snapshot().isEmpty)
    }
    XCTAssertEqual(try String(contentsOf: effects, encoding: .utf8), "applied\n")
    XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
  }

  func testBufferOptionsKeepDefaultsAndRejectValuesOutsideTheExistingEnvelope() throws {
    XCTAssertEqual(MCPStdioLimits.default.maximumBufferedLines, 256)
    XCTAssertEqual(try MCPStdioLimits().maximumBufferedLines, 256)
    let executable = URL(fileURLWithPath: "/bin/sh")
    XCTAssertEqual(
      try MCPStdioClientConfiguration(executableURL: executable).maximumBufferedFrames, 4_096)
    for count in [0, -1, 257, Int.max] {
      XCTAssertThrowsError(try MCPStdioLimits(maximumBufferedLines: count)) { error in
        XCTAssertEqual(
          error as? MCPJSONError,
          .invalidField(field: "maximumBufferedLines", reason: "must be between 1 and 256"))
      }
    }
    for count in [0, -1, 4_097, Int.max] {
      XCTAssertThrowsError(
        try MCPStdioClientConfiguration(executableURL: executable, maximumBufferedFrames: count)
      ) { error in
        XCTAssertEqual(
          error as? MCPJSONError,
          .invalidField(field: "maximumBufferedFrames", reason: "must be between 1 and 4096"))
      }
    }
    XCTAssertEqual(try MCPStdioLimits(maximumBufferedLines: 1).maximumBufferedLines, 1)
    XCTAssertEqual(
      try MCPStdioClientConfiguration(executableURL: executable, maximumBufferedFrames: 1)
        .maximumBufferedFrames, 1)
  }

  func testSmallRawBufferKeepsFragmentedMaximumFramesAndReportsTruncatedEOF() async throws {
    let complete = StdioTestPipe()
    defer { try? complete.read.close() }
    try complete.write.write(contentsOf: Data("abc\r\nx\n".utf8))
    try complete.write.close()
    let limits = try MCPStdioLimits(
      maximumFrameBytes: 3, readChunkBytes: 2, maximumBufferedLines: 4)
    var values: [Data] = []
    for try await line in MCPStdioIO.lines(from: complete.read, limits: limits) {
      values.append(line)
    }
    XCTAssertEqual(values, [Data("abc".utf8), Data("x".utf8)])

    let truncated = StdioTestPipe()
    defer { try? truncated.read.close() }
    try truncated.write.write(contentsOf: Data("abc".utf8))
    try truncated.write.close()
    do {
      for try await _ in MCPStdioIO.lines(from: truncated.read, limits: limits) {
        XCTFail("an incomplete line must not be delivered")
      }
      XCTFail("truncated EOF must fail even with a small queue")
    } catch {
      XCTAssertEqual(error as? MCPStdioError, .truncatedFrame)
    }
  }

  func testFourFrameProfileKeepsRealCatalogLargeResultAndShortProgressBurst() async throws {
    let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
      .appendingPathComponent("mcp-conformance-server")
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
      return XCTFail("the package's synthetic conformance server product is required")
    }
    let capture = StdioLifecycleCapture()
    let configuration = try MCPStdioClientConfiguration(
      executableURL: executable,
      limits: MCPStdioLimits(
        maximumFrameBytes: 2 * 1_024 * 1_024, readChunkBytes: 4_096,
        jsonLimits: MCPJSONLimits(
          maximumDocumentBytes: 2 * 1_024 * 1_024, maximumDepth: 32,
          maximumStringBytes: 1_024 * 1_024, maximumContainerElements: 4_096),
        maximumBufferedLines: 4),
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) },
      stderrPolicy: .discard, maximumBufferedFrames: 4)
    try await withLifecycleTransport(configuration) { transport in
      let client = try MCPClient(
        transport: transport,
        configuration: MCPClientConfiguration(
          implementation: MCPImplementation(name: "bounded-conformance-client", version: "1.0.0"),
          capabilities: MCPClientCapabilities(), maximumFramesPerRequest: 4))
      let discovery = try await client.discover()
      XCTAssertEqual(discovery.supportedVersions, [MCPProtocolVersion.current.rawValue])
      let catalog = try await client.listTools()
      XCTAssertTrue(catalog.tools.contains { $0.name == "echo" })
      let original = String(repeating: "x", count: 512 * 1_024) + " 원문 e\u{301}\r\n"
      let result = try await client.callTool(
        MCPCallToolParams(name: "echo", arguments: ["text": .string(original)]),
        progress: { update in
          if let value = update.progress.doubleValue { capture.recordProgress(value) }
        })
      XCTAssertFalse(result.isError)
      guard case .object(let object)? = result.structuredContent,
        let received = object["text"]?.stringValue
      else { return XCTFail("the real fixture's large echo result is missing") }
      XCTAssertEqual(Data(received.utf8), Data(original.utf8))
      XCTAssertGreaterThan(try result.json.encoded().count, 1_024 * 1_024)
      XCTAssertEqual(capture.progressSnapshot(), [0.5, 1])
      XCTAssertTrue(capture.snapshot().isEmpty)
      let after = try await client.listTools()
      XCTAssertEqual(after.tools.map(\.name), catalog.tools.map(\.name))
    }
    XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
  }

  func testSmallBufferFailureLeavesAnIndependentClientConnected() async throws {
    let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
      .appendingPathComponent("mcp-conformance-server")
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
      return XCTFail("the package's synthetic conformance server product is required")
    }
    let capture = StdioLifecycleCapture()
    let configuration = try MCPStdioClientConfiguration(
      executableURL: executable, limits: MCPStdioLimits(maximumBufferedLines: 4),
      restartPolicy: .singleLaunch, terminalHandler: { capture.record($0) },
      stderrPolicy: .discard, maximumBufferedFrames: 4)
    try await withLifecycleTransport(configuration) { transport in
      let client = try MCPClient(
        transport: transport,
        configuration: MCPClientConfiguration(
          implementation: MCPImplementation(name: "independent-bounded-client", version: "1.0.0"),
          capabilities: MCPClientCapabilities()))
      _ = try await client.discover()
      let before = try await client.listTools()
      try await assertParsedFrameOverflow(capacity: 1, rawCapacity: 4, batchSize: 1)
      let after = try await client.listTools()
      XCTAssertEqual(after.tools.map(\.name), before.tools.map(\.name))
      // singleLaunch plus the empty event list proves B continued on its original
      // child while A failed and was explicitly drained; no reconnect hides it.
      XCTAssertTrue(capture.snapshot().isEmpty)
    }
    XCTAssertEqual(capture.snapshot().map(\.reason), [.shutdown])
  }

  private func request(id: Int64) throws -> MCPWireRequest {
    let metadata = try MCPRequestMetadata(
      clientCapabilities: MCPClientCapabilities(),
      clientInfo: MCPImplementation(name: "stdio-source-client", version: "1.0.0")
    )
    return try MCPWireRequest(
      id: MCPRequestID(id),
      method: "server/discover",
      params: metadata.inserting(into: [:])
    )
  }

  private func oversizedRequest(id: Int64) throws -> MCPWireRequest {
    let metadata = try MCPRequestMetadata(
      clientCapabilities: MCPClientCapabilities(),
      clientInfo: MCPImplementation(name: "stdio-source-client", version: "1.0.0")
    )
    var params = try metadata.inserting(into: [:])
    params["payload"] = .string(String(repeating: "x", count: 4 * 1_024 * 1_024))
    return try MCPWireRequest(
      id: MCPRequestID(id),
      method: "server/discover",
      params: params
    )
  }

  private func childPIDs(at url: URL, count: Int) async -> [pid_t]? {
    for _ in 0..<100 {
      if let text = try? String(contentsOf: url, encoding: .utf8) {
        let values: [pid_t] = text.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        if values.count == count { return values }
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return nil
  }

  private func waitUntilProcessExited(_ pid: pid_t) async -> Bool {
    for _ in 0..<100 {
      if kill(pid, 0) != 0 { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return kill(pid, 0) != 0
  }

  private static func collectLines(
    from handle: FileHandle, maximumBufferedLines: Int = 256
  ) async throws -> [Data] {
    var values: [Data] = []
    for try await line in MCPStdioIO.lines(
      from: handle,
      limits: try MCPStdioLimits(
        maximumFrameBytes: 64, readChunkBytes: 8, maximumBufferedLines: maximumBufferedLines)
    ) {
      values.append(line)
    }
    return values
  }

  private func waitUntilReadable(_ handle: FileHandle) async -> Bool {
    // The oversized response is encoded before the first byte reaches the pipe. Observe the actual
    // descriptor state rather than assuming encoding finishes within the one-second fast path; the
    // full-suite warnings-as-errors run can legitimately add scheduler pressure here.
    for _ in 0..<500 {
      var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
      if poll(&descriptor, nfds_t(1), 0) > 0 { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return false
  }

  func testLineReaderTreatsEOFAsCleanOnlyAfterCompleteFrames() async throws {
    let complete = StdioTestPipe()
    try complete.write.write(contentsOf: Data("first\nsecond\r\n".utf8))
    try complete.write.close()
    let completeLines = try await Self.collectLines(from: complete.read)
    XCTAssertEqual(
      completeLines,
      [Data("first".utf8), Data("second".utf8)]
    )

    let truncated = StdioTestPipe()
    try truncated.write.write(contentsOf: Data("partial".utf8))
    try truncated.write.close()
    do {
      _ = try await Self.collectLines(from: truncated.read)
      XCTFail("EOF must not silently discard an unterminated stdio JSON frame")
    } catch let error as MCPStdioError {
      XCTAssertEqual(error, .truncatedFrame)
    }
  }

  func testLineReaderOwnsADescriptorDuplicateWithoutChangingCallerFlags() async throws {
    let pipe = StdioTestPipe()
    let initialFlags = fcntl(pipe.read.fileDescriptor, F_GETFL, 0)
    XCTAssertGreaterThanOrEqual(initialFlags, 0)

    try pipe.write.write(contentsOf: Data("owned\n".utf8))
    try pipe.write.close()

    let observed = try await Self.collectLines(from: pipe.read)
    XCTAssertEqual(observed, [Data("owned".utf8)])
    let finalFlags = fcntl(pipe.read.fileDescriptor, F_GETFL, 0)
    XCTAssertEqual(finalFlags, initialFlags)
    try pipe.read.close()
  }

  func testCancellingAQuietLineReaderDoesNotWaitForAnotherByte() async throws {
    let quiet = StdioTestPipe()
    let finished = expectation(description: "quiet stdio reader stopped")
    let reader = Task {
      defer { finished.fulfill() }
      do {
        for try await _ in MCPStdioIO.lines(from: quiet.read) {}
      } catch is CancellationError {
        // Cancellation is the expected terminal state for a quiet descriptor.
      }
    }

    await Task.yield()
    reader.cancel()
    await fulfillment(of: [finished], timeout: 0.25)
    try quiet.write.close()
    _ = await reader.result
  }

  func testClientCancellationWritesAProtocolFrameAndKeepsTheChildReusable() async throws {
    let script = #"""
      IFS= read -r _
      IFS= read -r cancellation
      case "$cancellation" in
        *'"method":"notifications/cancelled"'*) ;;
        *) exit 12 ;;
      esac
      case "$cancellation" in
        *'"requestId":1'*) ;;
        *) exit 13 ;;
      esac
      case "$cancellation" in
        *'"reason":"caller no longer needs the response"'*) ;;
        *) exit 14 ;;
      esac
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete"}}'
      """#
    let transport = MCPStdioClientTransport(
      configuration: try MCPStdioClientConfiguration(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script]
      )
    )
    do {
      let cancelled = try await transport.open(try request(id: 1))
      try await cancelled.cancel(reason: "caller no longer needs the response")
      do {
        _ = try await collectMCPStdioTestFrames(from: cancelled.frames)
        XCTFail("cancelling a stdio exchange must finish its local stream")
      } catch is CancellationError {
        // The shell only reads its third line after this cancellation notification arrives.
      }

      let reusable = try await transport.open(try request(id: 2))
      let frames = try await collectMCPStdioTestFrames(from: reusable.frames)
      if frames.count == 1, case .result(let result) = frames[0] {
        XCTAssertEqual(result.id, MCPRequestID(2))
      } else {
        XCTFail("child did not process the request after the cancellation notification")
      }
    } catch is MCPStdioTestTimeout {
      await transport.shutdown()
      XCTFail("child did not complete the cancellation/reuse protocol within one second")
      return
    } catch {
      await transport.shutdown()
      throw error
    }
    await transport.shutdown()
  }

  func testLateResponseAfterCancellationDoesNotPoisonTheSharedChild() async throws {
    let script = #"""
      IFS= read -r _
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete"}}'
      IFS= read -r _
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete"}}'
      """#
    let transport = MCPStdioClientTransport(
      configuration: try MCPStdioClientConfiguration(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script]
      )
    )
    do {
      let cancelled = try await transport.open(try request(id: 1))
      try await cancelled.cancel(reason: "ignore late response")
      _ = try? await collectMCPStdioTestFrames(from: cancelled.frames)

      let reusable = try await transport.open(try request(id: 2))
      let frames = try await collectMCPStdioTestFrames(from: reusable.frames)
      guard frames.count == 1, case .result(let result) = frames[0] else {
        await transport.shutdown()
        return XCTFail("a late response for a cancelled request must not poison stdio")
      }
      XCTAssertEqual(result.id, MCPRequestID(2))
    } catch is MCPStdioTestTimeout {
      await transport.shutdown()
      XCTFail("stdio child did not survive the late response")
      return
    } catch {
      await transport.shutdown()
      throw error
    }
    await transport.shutdown()
  }

  func testCancellingAWriteBlockedOnAFullPipeReturnsPromptly() async throws {
    MCPStdioSignalHandling.ignoreSIGPIPE()
    let pipe = StdioTestPipe()
    let writer = MCPStdioWriter(handle: pipe.write)
    let payload = Data(repeating: 0x78, count: 4 * 1_024 * 1_024)
    let writeTask = Task { try await writer.writeFrame(payload) }
    let responseStarted = await waitUntilReadable(pipe.read)
    XCTAssertTrue(responseStarted, "writer did not begin filling the pipe")

    let finished = expectation(description: "cancelled stdio write finished")
    writeTask.cancel()
    let observer = Task {
      _ = await writeTask.result
      finished.fulfill()
    }
    let result = await XCTWaiter.fulfillment(of: [finished], timeout: 1)
    if result != .completed {
      // Unblock a regressed implementation before awaiting its result, keeping the test process
      // from retaining a writer task after the failure is reported.
      try? pipe.read.close()
    }
    await observer.value
    let writeResult = await writeTask.result
    guard case .failure(let error) = writeResult else {
      try? await writer.close()
      try? pipe.read.close()
      return XCTFail("cancelling a blocked write must fail the write task")
    }
    XCTAssertTrue(error is CancellationError, "unexpected cancellation error: (error)")
    try? await writer.close()
    try? pipe.read.close()
    XCTAssertEqual(result, .completed)
  }

  func testClientFailsPendingRequestsWhenChildClosesStdoutBeforeResponding() async throws {
    let transport = MCPStdioClientTransport(
      configuration: try MCPStdioClientConfiguration(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "exec 1>&-; cat >/dev/null"]
      )
    )
    do {
      let exchange = try await transport.open(try request(id: 1))
      do {
        _ = try await collectMCPStdioTestFrames(from: exchange.frames)
        XCTFail("a pending stdio request cannot survive server stdout EOF")
      } catch let error as MCPStdioError {
        XCTAssertEqual(error, .io("stdout closed before pending requests completed"))
      }
    } catch is MCPStdioTestTimeout {
      await transport.shutdown()
      XCTFail("stdout EOF did not fail the pending exchange within one second")
      return
    } catch {
      await transport.shutdown()
      throw error
    }
    await transport.shutdown()
  }

  func testRoutingFailureKillsTermIgnoringChildBeforeTransportRestart() async throws {
    let temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString,
      isDirectory: true
    )
    try FileManager.default.createDirectory(
      at: temporaryDirectory,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
    var environment = ProcessInfo.processInfo.environment
    environment["MCP_TEST_STATE_DIRECTORY"] = temporaryDirectory.path
    let script = #"""
      run_file="$MCP_TEST_STATE_DIRECTORY/run"
      run=0
      if [ -f "$run_file" ]; then run=$(cat "$run_file"); fi
      run=$((run + 1))
      printf '%s' "$run" > "$run_file"
      printf '%s\n' "$$" > "$MCP_TEST_STATE_DIRECTORY/pid-$run"
      IFS= read -r _
      if [ "$run" -eq 1 ]; then
        trap '' TERM
        printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"unmatched","progress":1}}'
        while :; do sleep 1; done
      fi
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete"}}'
      """#
    let transport = MCPStdioClientTransport(
      configuration: try MCPStdioClientConfiguration(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script],
        environment: environment
      )
    )

    let exchange = try await transport.open(try request(id: 1))
    let firstPIDFile = temporaryDirectory.appendingPathComponent("pid-1")
    guard let firstPID = await childPIDs(at: firstPIDFile, count: 1)?.first else {
      await transport.shutdown()
      return XCTFail("child did not record its process ID")
    }
    defer {
      if kill(firstPID, 0) == 0 { _ = kill(firstPID, SIGKILL) }
    }

    do {
      _ = try await collectMCPStdioTestFrames(from: exchange.frames)
      XCTFail("an unmatched progress token must fail the shared stdio channel")
    } catch is MCPStdioError {
      // The routing error is intentionally channel-fatal; the child must be reaped as well.
    }

    let exitedBeforeRestart = await waitUntilProcessExited(firstPID)
    XCTAssertTrue(exitedBeforeRestart, "routing failure left the TERM-ignoring child process alive")

    let restarted = try await transport.open(try request(id: 2))
    let restartedFrames = try await collectMCPStdioTestFrames(from: restarted.frames)
    guard restartedFrames.count == 1, case .result(let result) = restartedFrames[0] else {
      await transport.shutdown()
      return XCTFail("transport did not serve a normal request after restarting its child")
    }
    XCTAssertEqual(result.id, MCPRequestID(2))
    let secondPIDFile = temporaryDirectory.appendingPathComponent("pid-2")
    guard let secondPID = await childPIDs(at: secondPIDFile, count: 1)?.first else {
      await transport.shutdown()
      return XCTFail("restarted child did not record its process ID")
    }
    XCTAssertNotEqual(firstPID, secondPID)
    await transport.shutdown()
  }

  func testShutdownPreventsAConcurrentOpenFromOrphaningANewChild() async throws {
    let transport = MCPStdioClientTransport(
      configuration: try MCPStdioClientConfiguration(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "trap '' TERM; while :; do sleep 1; done"]
      )
    )
    _ = try await transport.open(try request(id: 1))

    let firstShutdown = Task { await transport.shutdown() }
    try await Task.sleep(for: .milliseconds(20))
    let secondShutdown = Task { await transport.shutdown() }
    do {
      _ = try await transport.open(try request(id: 2))
      XCTFail("open must not launch a replacement child while shutdown is in progress")
    } catch let error as MCPStdioError {
      XCTAssertEqual(error, .processNotRunning)
    }

    await firstShutdown.value
    await secondShutdown.value
  }

  func testShutdownInterruptsAFullPipeHeldOpenByALongLivedDescendant() async throws {
    let temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString,
      isDirectory: true
    )
    try FileManager.default.createDirectory(
      at: temporaryDirectory,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
    let pidFile = temporaryDirectory.appendingPathComponent("child.pid")
    var environment = ProcessInfo.processInfo.environment
    environment["MCP_TEST_PID_FILE"] = pidFile.path

    let script = #"""
      trap '' TERM
      exec 3<&0
      /usr/bin/tail -f /dev/null <&3 &
      descendant=$!
      printf '%s %s' "$$" "$descendant" > "$MCP_TEST_PID_FILE"
      wait "$descendant"
      """#
    let transport = MCPStdioClientTransport(
      configuration: try MCPStdioClientConfiguration(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script],
        environment: environment
      )
    )
    let request = try oversizedRequest(id: 1)
    let openTask = Task { try await transport.open(request) }
    guard let pids = await childPIDs(at: pidFile, count: 2) else {
      openTask.cancel()
      await transport.shutdown()
      return XCTFail("child and descendant did not expose their process ids")
    }
    let childPID = pids[0]
    let descendantPID = pids[1]
    defer {
      _ = kill(childPID, SIGKILL)
      _ = kill(descendantPID, SIGKILL)
    }
    try await Task.sleep(for: .milliseconds(50))

    let shutdownFinished = expectation(description: "blocked stdio write was interrupted")
    let shutdownTask = Task {
      await transport.shutdown()
      shutdownFinished.fulfill()
    }
    let result = await XCTWaiter.fulfillment(of: [shutdownFinished], timeout: 2)
    if result != .completed {
      // Keep a regressed implementation from leaking the deliberately unresponsive child.
      _ = kill(childPID, SIGKILL)
      _ = kill(descendantPID, SIGKILL)
    }
    await shutdownTask.value
    _ = await openTask.result
    if result == .completed {
      XCTAssertEqual(
        kill(descendantPID, 0),
        0,
        "shutdown must complete even while the descendant still owns the pipe read descriptor"
      )
    }
    XCTAssertEqual(result, .completed)
  }

  func testCancellingABlockedOpenClosesTheCorruptedClientChannel() async throws {
    let temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString,
      isDirectory: true
    )
    try FileManager.default.createDirectory(
      at: temporaryDirectory,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
    let pidFile = temporaryDirectory.appendingPathComponent("child.pid")
    var environment = ProcessInfo.processInfo.environment
    environment["MCP_TEST_PID_FILE"] = pidFile.path
    let script = #"""
      trap '' TERM
      exec 3<&0
      /usr/bin/tail -f /dev/null <&3 &
      descendant=$!
      printf '%s %s' "$$" "$descendant" > "$MCP_TEST_PID_FILE"
      wait "$descendant"
      """#
    let transport = MCPStdioClientTransport(
      configuration: try MCPStdioClientConfiguration(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script],
        environment: environment
      )
    )
    let request = try oversizedRequest(id: 2)
    let openTask = Task { try await transport.open(request) }
    guard let pids = await childPIDs(at: pidFile, count: 2) else {
      openTask.cancel()
      await transport.shutdown()
      return XCTFail("child and descendant did not expose their process ids")
    }
    let childPID = pids[0]
    let descendantPID = pids[1]
    defer {
      _ = kill(childPID, SIGKILL)
      _ = kill(descendantPID, SIGKILL)
    }
    try await Task.sleep(for: .milliseconds(50))

    let openFinished = expectation(description: "cancelled blocked open finished")
    openTask.cancel()
    let observer = Task {
      _ = await openTask.result
      openFinished.fulfill()
    }
    let result = await XCTWaiter.fulfillment(of: [openFinished], timeout: 2)
    if result != .completed {
      _ = kill(childPID, SIGKILL)
      _ = kill(descendantPID, SIGKILL)
    }
    await observer.value
    let openResult = await openTask.result
    if case .failure(let error) = openResult {
      XCTAssertTrue(error is CancellationError)
    } else {
      XCTFail("cancelling the blocked open must fail it")
    }
    if result == .completed {
      XCTAssertEqual(
        kill(descendantPID, 0),
        0,
        "client cancellation must not rely on terminating a descriptor-owning descendant"
      )
    }
    await transport.shutdown()
    XCTAssertEqual(result, .completed)
  }

  func testServerInputEOFInterruptsAResponseBlockedOnAFullOutputPipe() async throws {
    var builder = try MCPServerBuilder(
      implementation: MCPImplementation(name: "blocked-stdio-server", version: "1.0.0")
    )
    let tool = try MCPTool(
      name: "large",
      description: String(repeating: "x", count: 4 * 1_024 * 1_024),
      inputSchema: ["type": .string("object")]
    )
    builder.setToolResolver { name, _ in name == tool.name ? tool : nil }
    try builder.register(MCPStandardMethods.listTools) { _, _ in
      MCPListToolsResult(tools: [tool])
    }
    try builder.register(MCPStandardMethods.callTool) { _, _ in
      try MCPCallToolResult(content: [])
    }
    let input = Pipe()
    let output = Pipe()
    let diagnostics = Pipe()
    let runner = MCPStdioServerRunner(
      server: try builder.build(),
      configuration: MCPStdioServerConfiguration(
        input: input.fileHandleForReading,
        output: output.fileHandleForWriting,
        errorOutput: diagnostics.fileHandleForWriting
      )
    )
    let runTask = Task { try await runner.run() }
    let requestWriter = MCPStdioWriter(handle: input.fileHandleForWriting)
    let metadata = try MCPRequestMetadata(
      clientCapabilities: MCPClientCapabilities(),
      clientInfo: MCPImplementation(name: "blocked-stdio-client", version: "1.0.0")
    )
    let request = try MCPWireRequest(
      id: MCPRequestID(3),
      method: MCPStandardMethods.listTools.descriptor.name,
      params: try metadata.inserting(into: [:])
    )
    try await requestWriter.write(.request(request))
    let responseStarted = await waitUntilReadable(output.fileHandleForReading)
    XCTAssertTrue(
      responseStarted,
      "server did not begin its oversized response"
    )
    try await Task.sleep(for: .milliseconds(50))
    try await requestWriter.close()

    let runFinished = expectation(description: "server stopped after input EOF")
    let observer = Task {
      _ = await runTask.result
      runFinished.fulfill()
    }
    let result = await XCTWaiter.fulfillment(of: [runFinished], timeout: 1)
    if result != .completed {
      try? output.fileHandleForReading.close()
    }
    await observer.value
    let runResult = await runTask.result
    if case .failure(let error) = runResult {
      throw error
    }
    try? output.fileHandleForReading.close()
    try? output.fileHandleForWriting.close()
    try? diagnostics.fileHandleForReading.close()
    try? diagnostics.fileHandleForWriting.close()
    XCTAssertEqual(result, .completed)
  }
}
