// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

/// Digest-bound fresh-PIN lease persistence, leased `Pin1Memory` candidate
/// isolation, and native iOS Safari Web eID coordinator/deadline invariants.
@Suite("Web eID fresh-PIN lease and native coordinator")
internal struct WebEidFreshPinLeaseTests {
  private static let digits = "1234"
  private static let otherDigits = "654321"
  private static let leaseTtlSeconds: TimeInterval = 60
  private static let expiredOffsetSeconds: TimeInterval = -5
  private static let dirMask = 0o777
  private static let maxCoordinatorEntries = 2
  private static let retentionSeconds: Int64 = 10
  private static let expiryAdvanceSeconds: Int64 = 15
  private static let deadlineSeconds: Int64 = 30
  private static let pastDeadlineSeconds: Int64 = 35
  private static let tabOne = 101
  private static let tabTwo = 202

  private static func serial(_ value: String) throws -> ChipSerial {
    try #require(ChipSerial(value: value))
  }

  private static func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("refineid-lease-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func present(_ candidate: consuming Pin1?) -> Bool {
    if let value = candidate {
      _ = value
      return true
    }
    return false
  }

  @Test("Lease store binds to exact digest, guards removal by leaseID, and enforces permissions")
  internal func leaseStoreDigestBindingExpiryAndPermissions() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)

    let now = Date()
    let webEidDigest = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let mtlsDigest = Data([0x11, 0x22, 0x33, 0x44])
    let leaseOne = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: webEidDigest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(leaseOne))
    #expect(store.activeLease(matchingDigest: webEidDigest, now: now) == leaseOne)
    #expect(store.activeLease(matchingDigest: mtlsDigest, now: now) == nil)

    // Verify 0700 directory and 0600 file permissions.
    let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
    let dirMode = (dirAttrs[.posixPermissions] as? Int) ?? 0
    #expect(dirMode & Self.dirMask == WebEidValues.bridgeDirectoryPermissions)
    let leaseFile = dir.appendingPathComponent(WebEidValues.freshPinLeaseFileName)
    let fileAttrs = try FileManager.default.attributesOfItem(atPath: leaseFile.path)
    let fileMode = (fileAttrs[.posixPermissions] as? Int) ?? 0
    #expect(fileMode & Self.dirMask == WebEidValues.bridgeFilePermissions)

    // Replacing with a second lease protects the newer lease from stale removal.
    let leaseTwo = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: mtlsDigest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(leaseTwo))
    store.removeLease(leaseID: leaseOne.leaseID)
    #expect(store.activeLease(now: now) == leaseTwo)
    store.removeLease(leaseID: leaseTwo.leaseID)
    #expect(store.activeLease(now: now) == nil)

    // Expired leases return nil and unlink the stale file.
    let expired = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: webEidDigest,
      expiresAt: now.addingTimeInterval(Self.expiredOffsetSeconds)
    )
    #expect(store.writeLease(expired))
    #expect(store.activeLease(now: now) == nil)
    #expect(!FileManager.default.fileExists(atPath: leaseFile.path))
  }

  @Test("Leased PIN candidates are single-use, lease-isolated, and invisible to unleased callers")
  internal func leasedPinCandidateIsolationAndAtomicClaim() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    let leaseA = UUID()
    let leaseB = UUID()

    #expect(
      memory.stageCandidate(
        digits: Self.digits,
        serial: card,
        operationID: UUID(),
        leaseID: leaseA
      )
    )
    // Unleased mTLS paths must never see or consume a leased candidate.
    #expect(!memory.holdsValue(serial: card))
    #expect(!memory.holdsCandidate(serial: card, leaseID: nil))
    let unleasedCheckout = present(memory.checkoutCandidate(serial: card))
    #expect(!unleasedCheckout)

    // Another lease on the same card cannot see or claim leaseA's candidate.
    #expect(!memory.holdsCandidate(serial: card, leaseID: leaseB))
    let wrongLeaseClaim = present(memory.takeCandidate(serial: card, leaseID: leaseB))
    #expect(!wrongLeaseClaim)

    // Matching lease claims atomically once; a second claim sees empty memory.
    #expect(memory.holdsCandidate(serial: card, leaseID: leaseA))
    let firstClaim = present(memory.takeCandidate(serial: card, leaseID: leaseA))
    #expect(firstClaim)
    let secondClaim = present(memory.takeCandidate(serial: card, leaseID: leaseA))
    #expect(!secondClaim)
    #expect(!memory.holdsCandidate(serial: card, leaseID: leaseA))
  }

  @Test("purgeCandidates drops stale leased and unleased candidates without erasing accepted PIN")
  internal func purgeCandidatesPreservesAcceptedPinForMtls() throws {
    let memory = Pin1Memory()
    let cardA = try Self.serial("SYNTHETIC-A")
    let cardB = try Self.serial("SYNTHETIC-B")
    let leaseA = UUID()
    let leaseB = UUID()

    guard let rawPin = Pin1(digits: Self.digits) else {
      Issue.record("synthetic PIN must construct")
      return
    }
    let maybeAcceptance = memory.acceptance(
      of: rawPin,
      serial: cardA,
      after: .verified,
      owner: Pin1Memory.Owner()
    )
    let acceptance = try #require(maybeAcceptance)
    memory.commit(acceptance)
    #expect(
      memory.stageCandidate(
        digits: Self.otherDigits,
        serial: cardB,
        operationID: UUID(),
        leaseID: leaseA
      )
    )

    memory.purgeCandidates(notMatchingLeaseID: leaseB)
    #expect(!memory.holdsCandidate(serial: cardB, leaseID: leaseA))
    #expect(memory.holdsAccepted(serial: cardA))
  }

  @Test("Coordinator enforces live (requestId, origin, tabId) cancellation and drain handoff")
  internal func coordinatorLiveCancellationAndDrain() {
    typealias Key = WebEidNativeAuthCoordinator<String>.Key
    let coordinator = WebEidNativeAuthCoordinator<String>(
      earlyCancelRetentionSeconds: Self.retentionSeconds,
      maxEarlyCancelEntries: Self.maxCoordinatorEntries
    )
    let start = ContinuousClock.now
    let keyA = Key(requestId: "req-1", origin: "https://tara.ria.ee", tabId: Self.tabOne)
    let wrongOrigin = Key(requestId: "req-1", origin: "https://evil.example", tabId: Self.tabOne)
    let wrongTab = Key(requestId: "req-1", origin: "https://tara.ria.ee", tabId: Self.tabTwo)

    let id1 = UUID()
    #expect(coordinator.claim(authID: id1, key: keyA, handle: "op-1", now: start) == .installed)
    #expect(coordinator.cancel(key: wrongOrigin, now: start) == nil)
    #expect(coordinator.cancel(key: wrongTab, now: start) == nil)
    #expect(
      coordinator.claim(authID: UUID(), key: nil, handle: "op-2", now: start) == .actionPending
    )
    #expect(coordinator.cancel(key: keyA, now: start) == "op-1")
    #expect(
      coordinator.claim(authID: UUID(), key: nil, handle: "op-3", now: start)
        == .handoffWhileDraining
    )
    coordinator.finishWorker(authID: id1)
    #expect(coordinator.claim(authID: UUID(), key: nil, handle: "op-4", now: start) == .installed)
  }

  @Test("Coordinator enforces (requestId, origin, tabId) early cancellation and TTL pruning")
  internal func coordinatorEarlyCancellationBindingAndPruning() {
    typealias Key = WebEidNativeAuthCoordinator<String>.Key
    let coordinator = WebEidNativeAuthCoordinator<String>(
      earlyCancelRetentionSeconds: Self.retentionSeconds,
      maxEarlyCancelEntries: Self.maxCoordinatorEntries
    )
    let start = ContinuousClock.now
    let target = Key(requestId: "req-1", origin: "https://tara.ria.ee", tabId: Self.tabOne)
    let wrongOrigin = Key(requestId: "req-1", origin: "https://evil.example", tabId: Self.tabOne)
    let wrongTab = Key(requestId: "req-1", origin: "https://tara.ria.ee", tabId: Self.tabTwo)

    // Mismatched early cancels must not cancel the legitimate request.
    #expect(coordinator.cancel(key: wrongOrigin, now: start) == nil)
    #expect(coordinator.cancel(key: wrongTab, now: start) == nil)
    let liveID = UUID()
    #expect(
      coordinator.claim(authID: liveID, key: target, handle: "op-1", now: start) == .installed
    )
    coordinator.finishWorker(authID: liveID)

    // Exact early cancel matches once; expired early cancel is pruned cleanly.
    let noTabKey = Key(requestId: "req-2", origin: "https://tara.ria.ee", tabId: nil)
    #expect(coordinator.cancel(key: noTabKey, now: start) == nil)
    #expect(
      coordinator.claim(authID: UUID(), key: noTabKey, handle: "op-2", now: start)
        == .earlyCancelled
    )

    let expiringKey = Key(requestId: "req-3", origin: "https://tara.ria.ee", tabId: Self.tabOne)
    #expect(coordinator.cancel(key: expiringKey, now: start) == nil)
    let afterExpiry = start + .seconds(Self.expiryAdvanceSeconds)
    #expect(
      coordinator.claim(authID: UUID(), key: expiringKey, handle: "op-3", now: afterExpiry)
        == .installed
    )
  }

  @Test("Completion gate adjudicates late provider errors as timedOut even if timer is delayed")
  internal func completionGateRejectsLateErrorAfterDeadline() {
    let start = ContinuousClock.now
    let gate = WebEidCompletionGate(deadline: start + .seconds(Self.deadlineSeconds))
    let afterDeadline = start + .seconds(Self.pastDeadlineSeconds)

    // Worker fails after deadline before the dispatch timer fires -> must deliver timedOut.
    #expect(gate.claimIfWithinDeadline(now: afterDeadline) == .timedOut)
    #expect(gate.isFinished)
    // Delayed dispatch timer cannot double-complete.
    #expect(!gate.claimTerminal())
    #expect(gate.claimIfWithinDeadline(now: start) == .alreadyClaimed)

    // Within deadline -> proceeds once and blocks subsequent timeout.
    let liveGate = WebEidCompletionGate(deadline: start + .seconds(Self.deadlineSeconds))
    let decision = liveGate.claimIfWithinDeadline(now: start)
    if case .proceed(let remaining) = decision {
      #expect(remaining > 0)
    } else {
      Issue.record("expected proceed before deadline")
    }
    #expect(!liveGate.claimTerminal())
  }
}
