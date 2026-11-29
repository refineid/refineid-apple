// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation
import Testing

/// Unit tests for the App Group file-backed Web eID IPC bridge store.
@Suite("Web eID Bridge Store")
internal struct WebEidBridgeStoreTests {
  // MARK: Nested Types

  private enum Fixtures {
    static let staleMarginSeconds: TimeInterval = 60
    static let permissionsMask = 0o777
    static let olderRequestOffsetSeconds: TimeInterval = -10
    static let newerRequestOffsetSeconds: TimeInterval = -2
    static let activeLifetimeSeconds: TimeInterval = 120
    static let expiredOffsetSeconds: TimeInterval = -1
  }

  // MARK: Static Functions

  private static func makeTempBridgeDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("refineid-webeid-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  // MARK: Functions

  @Test("Bridge writes 0600 files, orders by timestamp, consumes once, and sweeps stale entries")
  internal func bridgeStoreRoundTripAndSweep() throws {
    let tempDir = try Self.makeTempBridgeDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WebEidBridgeStore(directory: tempDir)
    let now = Date()
    let expiresAt = now.addingTimeInterval(Fixtures.activeLifetimeSeconds)
    let older = WebEidBridgeRequest(
      nonce: UUID(),
      createdAt: now.addingTimeInterval(Fixtures.olderRequestOffsetSeconds),
      expiresAt: expiresAt,
      command: .status
    )
    let newer = WebEidBridgeRequest(
      nonce: UUID(),
      createdAt: now.addingTimeInterval(Fixtures.newerRequestOffsetSeconds),
      expiresAt: expiresAt,
      command: .status
    )

    #expect(store.writeRequest(older))
    #expect(store.writeRequest(newer))
    #expect(store.hasPendingUnexpiredRequest(now: now))

    let firstFile = tempDir.appendingPathComponent("\(older.nonce.uuidString).request.json")
    let attributes = try FileManager.default.attributesOfItem(atPath: firstFile.path)
    let mode = try #require(attributes[.posixPermissions] as? Int)
    #expect((mode & Fixtures.permissionsMask) == WebEidValues.bridgeFilePermissions)

    #expect(store.takeOldestPendingRequest(now: now) == older)
    #expect(store.takeOldestPendingRequest(now: now) == newer)
    #expect(store.takeOldestPendingRequest(now: now) == nil)
    #expect(!store.hasPendingUnexpiredRequest(now: now))

    let response = WebEidBridgeResponse(
      nonce: older.nonce,
      payload: .status(version: WebEidValues.compatibleProtocolVersion)
    )
    #expect(store.writeResponse(response))
    #expect(store.takeResponse(nonce: older.nonce) == response)
    #expect(store.takeResponse(nonce: older.nonce) == nil)
  }

  @Test("Bridge drops expired requests and sweeps stale entries")
  internal func bridgeStoreDropsExpiredAndSweepsStale() throws {
    let tempDir = try Self.makeTempBridgeDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WebEidBridgeStore(directory: tempDir)
    let now = Date()
    let expiresAt = now.addingTimeInterval(Fixtures.activeLifetimeSeconds)

    let expired = WebEidBridgeRequest(
      nonce: UUID(),
      createdAt: now.addingTimeInterval(Fixtures.olderRequestOffsetSeconds),
      expiresAt: now.addingTimeInterval(Fixtures.expiredOffsetSeconds),
      command: .status
    )
    #expect(store.writeRequest(expired))
    #expect(store.takeOldestPendingRequest(now: now) == nil)

    let stale = WebEidBridgeRequest(
      nonce: UUID(),
      createdAt: now,
      expiresAt: expiresAt,
      command: .status
    )
    #expect(store.writeRequest(stale))
    let futureNow = now.addingTimeInterval(
      WebEidValues.staleBridgeFileAgeSeconds + Fixtures.staleMarginSeconds
    )
    store.sweepStaleFiles(now: futureNow)
    #expect(store.takeOldestPendingRequest(now: futureNow) == nil)
  }

  @Test("Bridge claims a specific unexpired nonce without touching other requests")
  internal func takePendingRequestByNonce() throws {
    let tempDir = try Self.makeTempBridgeDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WebEidBridgeStore(directory: tempDir)
    let now = Date()
    let expiresAt = now.addingTimeInterval(Fixtures.activeLifetimeSeconds)
    let first = WebEidBridgeRequest(
      nonce: UUID(),
      createdAt: now.addingTimeInterval(Fixtures.olderRequestOffsetSeconds),
      expiresAt: expiresAt,
      command: .status
    )
    let second = WebEidBridgeRequest(
      nonce: UUID(),
      createdAt: now.addingTimeInterval(Fixtures.newerRequestOffsetSeconds),
      expiresAt: expiresAt,
      command: .status
    )
    let expired = WebEidBridgeRequest(
      nonce: UUID(),
      createdAt: now.addingTimeInterval(Fixtures.olderRequestOffsetSeconds),
      expiresAt: now.addingTimeInterval(Fixtures.expiredOffsetSeconds),
      command: .status
    )

    #expect(store.writeRequest(first))
    #expect(store.writeRequest(second))
    #expect(store.writeRequest(expired))

    #expect(store.takePendingRequest(nonce: second.nonce, now: now) == second)
    #expect(store.takePendingRequest(nonce: second.nonce, now: now) == nil)
    #expect(store.takePendingRequest(nonce: expired.nonce, now: now) == nil)
    #expect(store.takePendingRequest(nonce: first.nonce, now: now) == first)
    #expect(store.takeOldestPendingRequest(now: now) == nil)
  }

  @Test("iOS handoff URL encodes and strictly validates the opaque request nonce")
  internal func iosHandoffURLRoundTripAndValidation() throws {
    let nonce = UUID()
    let url = WebEidValues.iosLaunchURL(nonce: nonce)
    #expect(url.absoluteString == "refineid://web-eid?nonce=\(nonce.uuidString)")
    #expect(WebEidValues.nonce(fromIOSLaunchURL: url) == nonce)

    let rejected = [
      "https://web-eid?nonce=\(nonce.uuidString)",
      "refineid://other-host?nonce=\(nonce.uuidString)",
      "refineid://web-eid/extra?nonce=\(nonce.uuidString)",
      "refineid://user@web-eid?nonce=\(nonce.uuidString)",
      "refineid://web-eid:443?nonce=\(nonce.uuidString)",
      "refineid://web-eid?nonce=\(nonce.uuidString)#frag",
      "refineid://web-eid?nonce=not-a-uuid",
      "refineid://web-eid?nonce=\(nonce.uuidString)&origin=https://evil.example",
      "refineid://web-eid",
    ]
    for candidate in rejected {
      let parsed = try #require(URL(string: candidate))
      #expect(WebEidValues.nonce(fromIOSLaunchURL: parsed) == nil)
    }
  }

  @Test("Bridge records, checks, and clears cancellation markers per nonce")
  internal func cancellationMarkersRoundTrip() throws {
    let tempDir = try Self.makeTempBridgeDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WebEidBridgeStore(directory: tempDir)
    let nonce = UUID()
    let other = UUID()

    #expect(!store.isCancelled(nonce: nonce))
    #expect(store.writeCancellation(nonce: nonce))
    #expect(store.isCancelled(nonce: nonce))
    #expect(!store.isCancelled(nonce: other))

    store.removeCancellation(nonce: nonce)
    #expect(!store.isCancelled(nonce: nonce))
  }

  @Test("Handoff bindings persist across restarts and stale auxiliary files are swept")
  internal func handoffBindingsAndStaleCleanup() throws {
    let tempDir = try Self.makeTempBridgeDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WebEidBridgeStore(directory: tempDir)
    let now = Date()
    let nonce = UUID()
    let binding = WebEidHandoffBinding(
      nonce: nonce,
      origin: "https://tara.ria.ee",
      action: "web-eid:authenticate",
      tabId: 7,
      expiresAt: now.addingTimeInterval(Fixtures.activeLifetimeSeconds)
    )

    #expect(store.writeHandoffBinding(binding))
    #expect(store.readHandoffBinding(nonce: nonce) == binding)
    #expect(store.writeCancellation(nonce: nonce))

    let futureNow = now.addingTimeInterval(
      WebEidValues.staleBridgeFileAgeSeconds + Fixtures.staleMarginSeconds
    )
    store.sweepStaleFiles(now: futureNow)
    #expect(store.readHandoffBinding(nonce: nonce) == nil)
    #expect(!store.isCancelled(nonce: nonce))
  }

  @Test("Debug bridge trace appends sanitized bounded entries with 0600 permissions")
  internal func debugBridgeTraceAppendsAndBounds() throws {
    let tempDir = try Self.makeTempBridgeDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WebEidBridgeStore(directory: tempDir)
    store.appendDebugTrace(.statusOK)
    store.appendDebugTrace(.iosHandoff(action: .authenticate))

    let lines = store.readDebugTrace()
    #expect(lines.count == 2)
    #expect(lines[0].hasSuffix(" status -> ok"))
    #expect(lines[1].hasSuffix(" web-eid:authenticate -> ios-handoff"))

    let traceFile = tempDir.appendingPathComponent("debug-trace.log")
    let attributes = try FileManager.default.attributesOfItem(atPath: traceFile.path)
    let mode = try #require(attributes[.posixPermissions] as? Int)
    #expect((mode & Fixtures.permissionsMask) == WebEidValues.bridgeFilePermissions)

    let overflowEntryCount = 120
    let maximumTraceBytes = 4_096
    for _ in 0..<overflowEntryCount {
      store.appendDebugTrace(.pollDelivered(action: .authenticate, errorCode: nil))
    }
    let boundedData = try Data(contentsOf: traceFile)
    #expect(boundedData.count <= maximumTraceBytes)
    let boundedLines = store.readDebugTrace()
    #expect(!boundedLines.isEmpty)
    #expect(boundedLines.allSatisfy { $0.contains("poll(web-eid:authenticate) -> ok") })
  }
}
