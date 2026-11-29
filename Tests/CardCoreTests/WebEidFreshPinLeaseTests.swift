// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation
import Testing

@testable import CardCore

#if canImport(Darwin)
  import Darwin
  import os
#endif

/// Per-ceremony fresh-PIN lease ACID transitions, cross-process revocation,
/// single-use receipt races, and `Pin1Memory` isolation & idle expiry tests.
@Suite("Web eID fresh-PIN lease, receipt, and candidate isolation")
internal struct WebEidFreshPinLeaseTests {
  private static let digits = "1234"
  private static let otherDigits = "654321"
  private static let leaseTtlSeconds: TimeInterval = 60
  private static let expiredOffsetSeconds: TimeInterval = -5
  private static let shortAutoExpirySeconds: TimeInterval = 0.08
  private static let autoExpiryPollSleepMicroseconds: useconds_t = 20_000
  private static let autoExpiryMaxPolls = 50
  private static let dirMask = 0o777
  private static let concurrentConsumerCount = 16

  private static func serial(_ value: String) throws -> ChipSerial {
    try #require(ChipSerial(value: value))
  }

  private static func pin(_ digits: String) -> Pin1 {
    guard let pin = Pin1(digits: digits) else {
      fatalError("test PIN must be valid")
    }
    return pin
  }

  private static func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("refineid-lease-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private static func leaseURL(in dir: URL, leaseID: UUID) -> URL {
    dir.appendingPathComponent(
      WebEidValues.freshPinLeaseFilePrefix + leaseID.uuidString + WebEidValues.freshPinFileSuffix
    )
  }

  private func present(_ candidate: consuming Pin1?) -> Bool {
    if let value = candidate {
      _ = value
      return true
    }
    return false
  }

  @Test("Per-ceremony leases enforce exclusive write, 0600 mode, and expired-digest termination")
  internal func exclusiveLeasesPermissionsAndExpiredDigestTermination() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digestA = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let otherDigest = Data([0x55, 0x66, 0x77, 0x88])
    let expired = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digestA,
      expiresAt: now.addingTimeInterval(Self.expiredOffsetSeconds)
    )
    #expect(!store.writeLease(expired, now: now))

    let leaseOne = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digestA,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(leaseOne, now: now))
    #expect(!store.writeLease(leaseOne, now: now))

    let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
    #expect(
      ((dirAttrs[.posixPermissions] as? Int) ?? 0) & Self.dirMask
        == WebEidValues.bridgeDirectoryPermissions
    )
    let fileURL = Self.leaseURL(in: dir, leaseID: leaseOne.leaseID)
    let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    #expect(
      ((fileAttrs[.posixPermissions] as? Int) ?? 0) & Self.dirMask
        == WebEidValues.bridgeFilePermissions
    )

    // After expiry, the matching digest sees `.terminated` (never `.unleased`),
    // while an unrelated mTLS digest stays `.unleased` and the file stays unlinked-free.
    let later = now.addingTimeInterval(Self.leaseTtlSeconds + 1)
    let expiredMatch = store.inspectLeases(matchingDigest: digestA, now: later)
    #expect(expiredMatch.matchedTerminatedLease)
    #expect(expiredMatch.terminatedLeaseIDs.contains(leaseOne.leaseID))
    #expect(WebEidTokenSignPolicy.evaluate(snapshot: expiredMatch) == .terminated)
    let unrelated = store.inspectLeases(matchingDigest: otherDigest, now: later)
    #expect(WebEidTokenSignPolicy.evaluate(snapshot: unrelated) == .unleased)
    #expect(FileManager.default.fileExists(atPath: fileURL.path))
  }

  @Test("Revocation preserves digest binding, never resurrects unlinked leases, supports hash")
  internal func revocationCrossProcessHashAndNoResurrectionAfterRemove() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digestA = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let digestB = Data([0x11, 0x22, 0x33, 0x44])
    let cancelHash = WebEidFreshPinLease.cancellationKeyHash(
      requestId: "req-9", origin: "https://tara.ria.ee", tabId: 7
    )
    let leaseOne = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digestA,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    let leaseTwo = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digestB,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds),
      cancellationKeyHash: cancelHash
    )
    #expect(store.writeLease(leaseOne, now: now))
    #expect(store.writeLease(leaseTwo, now: now))
    #expect(store.revokeLease(leaseID: leaseOne.leaseID) == .revoked)
    #expect(store.inspectLeases(matchingDigest: digestA, now: now).matchedTerminatedLease)

    // Revoking after removeLease must return .notFound and never recreate an orphan file.
    store.removeLease(leaseID: leaseOne.leaseID)
    #expect(store.revokeLease(leaseID: leaseOne.leaseID) == .notFound)
    let leaseOnePath = Self.leaseURL(in: dir, leaseID: leaseOne.leaseID).path
    #expect(!FileManager.default.fileExists(atPath: leaseOnePath))

    // Cross-process revocation by cancellationKeyHash revokes leaseTwo cleanly.
    #expect(store.revokeMatchingLeases(cancellationKeyHash: cancelHash) == 1)
    #expect(store.inspectLeases(matchingDigest: digestB, now: now).matchedTerminatedLease)
  }

  @Test("Corrupt, missing/null state, mismatched filename, and duplicate leases withhold match")
  internal func corruptMissingStateMismatchAndAmbiguityWithholdMatch() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digest = Data([0x42, 0x43, 0x44])
    let validLease = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(validLease, now: now))

    let digestBase64 = validLease.digestSHA256.base64EncodedString()
    let missingStateID = UUID()
    let nullStateID = UUID()
    let badPayloads: [(UUID, Data)] = [
      (UUID(), Data("not-json".utf8)),
      (UUID(), try JSONEncoder().encode(validLease)),
      (
        missingStateID,
        Data(
          ("{\"leaseID\":\"\(missingStateID.uuidString)\","
            + "\"digestSHA256\":\"\(digestBase64)\",\"expiresAt\":9999999999}").utf8
        )
      ),
      (
        nullStateID,
        Data(
          ("{\"leaseID\":\"\(nullStateID.uuidString)\","
            + "\"digestSHA256\":\"\(digestBase64)\",\"expiresAt\":9999999999,\"state\":null}").utf8
        )
      ),
    ]
    for (fileID, payload) in badPayloads {
      let url = Self.leaseURL(in: dir, leaseID: fileID)
      try payload.write(to: url)
      #expect(chmod(url.path, mode_t(WebEidValues.bridgeFilePermissions)) == 0)
      let snap = store.inspectLeases(matchingDigest: digest, now: now)
      #expect(snap.hasIncompleteInspection && snap.matchedLease == nil)
      try FileManager.default.removeItem(at: url)
    }

    let dupLease = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(dupLease, now: now))
    let dupSnap = store.inspectLeases(matchingDigest: digest, now: now)
    #expect(!dupSnap.hasIncompleteInspection)
    #expect(dupSnap.hasActiveLease && dupSnap.matchedLease == nil)
  }

  @Test("Receipt requires active lease, validates bindings, wins once, blocks post-consume write")
  internal func receiptLifecycleBindingsAndConcurrentRace() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digest = Data([0x01, 0x02, 0x03, 0x04])
    let sig = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let certDER = Data([0x30, 0x82, 0x01, 0x00])
    let lease = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    let receipt = WebEidFreshPinReceipt(
      leaseID: lease.leaseID, signingDigest: digest,
      signature: sig, certificateSHA256: Data(SHA256.hash(data: certDER))
    )
    // Cannot publish receipt without an active lease.
    #expect(!store.writeReceipt(receipt, now: now))
    #expect(store.writeLease(lease, now: now))
    #expect(store.writeReceipt(receipt, now: now))
    #expect(!store.writeReceipt(receipt, now: now))

    let wins = OSAllocatedUnfairLock(initialState: [WebEidFreshPinReceipt]())
    DispatchQueue.concurrentPerform(iterations: Self.concurrentConsumerCount) { _ in
      if let taken = store.takeReceipt(leaseID: lease.leaseID, now: now) {
        wins.withLock { $0.append(taken) }
      }
    }
    let winners = wins.withLock { $0 }
    #expect(winners.count == 1)
    let claimed = try #require(winners.first)
    #expect(claimed.matches(lease: lease, signature: sig, certificateDER: certDER))
    #expect(!claimed.matches(lease: lease, signature: Data([0x00]), certificateDER: certDER))
    #expect(!claimed.matches(lease: lease, signature: sig, certificateDER: Data([0x00])))
    // Lease is now `.consumed`: a second receipt publication MUST be refused.
    #expect(!store.writeReceipt(receipt, now: now))
    #expect(store.inspectLeases(matchingDigest: digest, now: now).matchedTerminatedLease)
  }

  @Test("Leased candidates stay isolated from mTLS candidates and auto-expire while idle")
  internal func leasedIsolationFromMtlsCandidateAndAutomaticIdleExpiry() throws {
    let memory = Pin1Memory()
    let cardA = try Self.serial("SYNTHETIC-A")
    let cardB = try Self.serial("SYNTHETIC-B")
    let leaseLive = UUID()
    let leaseShort = UUID()
    let now = Date()

    // Stage an unleased mTLS candidate AND a leased Web eID candidate on cardA.
    #expect(memory.stageCandidate(digits: Self.digits, serial: cardA, operationID: UUID()))
    let liveTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: leaseLive,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(memory.stageLeasedCandidate(digits: Self.otherDigits, for: liveTarget, now: now))
    let wrongCardTake = present(
      memory.takeLeasedCandidate(serial: cardB, leaseID: leaseLive, now: now)
    )
    #expect(!wrongCardTake)
    let liveTake = present(memory.takeLeasedCandidate(serial: cardA, leaseID: leaseLive, now: now))
    #expect(liveTake)
    // Unleased mTLS candidate must remain untouched after leased candidate checkout.
    #expect(memory.holdsUnleasedCandidate(serial: cardA))

    // Already-expired leased candidate is refused at staging time.
    let alreadyExpired = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: UUID(),
      expiresAt: now.addingTimeInterval(Self.expiredOffsetSeconds)
    )
    #expect(!memory.stageLeasedCandidate(digits: Self.otherDigits, for: alreadyExpired, now: now))

    // Short-TTL leased candidate is deleted automatically while idle (no manual purge).
    let shortTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: leaseShort,
      expiresAt: Date().addingTimeInterval(Self.shortAutoExpirySeconds)
    )
    #expect(memory.stageLeasedCandidate(digits: Self.otherDigits, for: shortTarget))
    var cleared = false
    for _ in 0..<Self.autoExpiryMaxPolls {
      if !memory.holdsLeasedCandidate(serial: cardA, leaseID: leaseShort, now: .distantPast) {
        cleared = true
        break
      }
      usleep(Self.autoExpiryPollSleepMicroseconds)
    }
    #expect(cleared)
  }
}
