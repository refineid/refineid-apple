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
/// errno-preserving directory checks, and single-use receipt concurrency tests.
@Suite("Web eID fresh-PIN lease and receipt ACID checks")
internal struct WebEidFreshPinLeaseTests {
  private static let leaseTtlSeconds: TimeInterval = 60
  private static let expiredOffsetSeconds: TimeInterval = -5
  private static let dirMask = 0o777
  private static let concurrentConsumerCount = 16
  private static let inaccessibleDirMode: mode_t = 0o000
  private static let restorableDirMode: mode_t = 0o700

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
    #expect(store.writeLease(expired, now: { now }) == .storageFailure)

    let leaseOne = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digestA,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(leaseOne, now: { now }) == .written)
    #expect(store.writeLease(leaseOne, now: { now }) == .storageFailure)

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

    let later = now.addingTimeInterval(Self.leaseTtlSeconds + 1)
    let expiredMatch = store.inspectLeases(matchingDigest: digestA, now: { later })
    #expect(expiredMatch.matchedTerminatedLease)
    #expect(WebEidTokenSignPolicy.evaluate(snapshot: expiredMatch) == .terminated)
    let unrelated = store.inspectLeases(matchingDigest: otherDigest, now: { later })
    #expect(WebEidTokenSignPolicy.evaluate(snapshot: unrelated) == .unleased)
    #expect(FileManager.default.fileExists(atPath: fileURL.path))
  }

  @Test("Revocation preserves binding, never resurrects unlinked leases, fails closed on EACCES")
  internal func revocationCrossProcessHashAndInaccessibleDirectory() throws {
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
    #expect(store.writeLease(leaseOne, now: { now }) == .written)
    #expect(store.writeLease(leaseTwo, now: { now }) == .written)
    #expect(store.revokeLease(leaseID: leaseOne.leaseID) == .revoked)
    store.removeLease(leaseID: leaseOne.leaseID)
    #expect(store.revokeLease(leaseID: leaseOne.leaseID) == .notFound)
    let leaseOnePath = Self.leaseURL(in: dir, leaseID: leaseOne.leaseID).path
    #expect(!FileManager.default.fileExists(atPath: leaseOnePath))

    #expect(store.revokeMatchingLeases(cancellationKeyHash: cancelHash) == 1)
    #expect(store.inspectLeases(matchingDigest: digestB, now: { now }).matchedTerminatedLease)

    // Cancellation tombstone blocks subsequent writeLease and hides an active lease crash-safely.
    let crashHash = WebEidFreshPinLease.cancellationKeyHash(
      requestId: "req-crash", origin: "https://tara.ria.ee", tabId: 8
    )
    let preCancelLease = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digestA,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds),
      cancellationKeyHash: crashHash
    )
    #expect(store.recordCancellation(cancellationKeyHash: crashHash, now: { now }) == 0)
    #expect(store.writeLease(preCancelLease, now: { now }) == .cancelled)

    // Inaccessible parent directory must fail closed (.failClosed / .storageFailure), not .empty.
    if geteuid() != 0 {
      let lockedParent = try Self.makeTempDirectory()
      defer {
        _ = chmod(lockedParent.path, Self.restorableDirMode)
        try? FileManager.default.removeItem(at: lockedParent)
      }
      let nested = lockedParent.appendingPathComponent("bridge", isDirectory: true)
      let lockedStore = WebEidFreshPinLeaseStore(directory: nested)
      #expect(chmod(lockedParent.path, Self.inaccessibleDirMode) == 0)
      #expect(lockedStore.inspectLeases(now: { now }) == .failClosed)
      #expect(lockedStore.revokeLease(leaseID: UUID()) == .storageFailure)
    }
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
    #expect(store.writeLease(validLease, now: { now }) == .written)

    let digestBase64 = validLease.digestSHA256.base64EncodedString()
    let missingID = UUID()
    let nullID = UUID()
    let badPayloads: [(UUID, Data)] = [
      (UUID(), Data("not-json".utf8)),
      (UUID(), try JSONEncoder().encode(validLease)),
      (
        missingID,
        Data(
          ("{\"leaseID\":\"\(missingID.uuidString)\","
            + "\"digestSHA256\":\"\(digestBase64)\",\"expiresAt\":9999999999}").utf8
        )
      ),
      (
        nullID,
        Data(
          ("{\"leaseID\":\"\(nullID.uuidString)\","
            + "\"digestSHA256\":\"\(digestBase64)\",\"expiresAt\":9999999999,\"state\":null}").utf8
        )
      ),
    ]
    for (fileID, payload) in badPayloads {
      let url = Self.leaseURL(in: dir, leaseID: fileID)
      try payload.write(to: url)
      #expect(chmod(url.path, mode_t(WebEidValues.bridgeFilePermissions)) == 0)
      let snap = store.inspectLeases(matchingDigest: digest, now: { now })
      #expect(snap.hasIncompleteInspection && snap.matchedLease == nil)
      #expect(store.isCancelledOrRevoked(leaseID: fileID, cancellationKeyHash: nil, now: { now }))
      try FileManager.default.removeItem(at: url)
    }

    let dupLease = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(dupLease, now: { now }) == .written)
    let dupSnap = store.inspectLeases(matchingDigest: digest, now: { now })
    #expect(!dupSnap.hasIncompleteInspection)
    #expect(dupSnap.hasActiveLease && dupSnap.matchedLease == nil)
  }

  @Test("Receipt validates all 4 bindings, rejects wrong digest, and wins once across separate FDs")
  internal func receiptBindingsExpiryAndSeparateStoreConcurrentRace() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digest = Data([0x01, 0x02, 0x03, 0x04])
    let otherDigest = Data([0x09, 0x08, 0x07, 0x06])
    let sig = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let certDER = Data([0x30, 0x82, 0x01, 0x00])
    let expiresAt = now.addingTimeInterval(Self.leaseTtlSeconds)
    let lease = WebEidFreshPinLease(leaseID: UUID(), signingDigest: digest, expiresAt: expiresAt)
    let otherIDLease = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digest, expiresAt: expiresAt
    )
    let otherDigestLease = WebEidFreshPinLease(
      leaseID: lease.leaseID, signingDigest: otherDigest, expiresAt: expiresAt
    )
    let receipt = WebEidFreshPinReceipt(
      leaseID: lease.leaseID, signingDigest: digest,
      signature: sig, certificateSHA256: Data(SHA256.hash(data: certDER))
    )
    let wrongDigestReceipt = WebEidFreshPinReceipt(
      leaseID: lease.leaseID, signingDigest: otherDigest,
      signature: sig, certificateSHA256: Data(SHA256.hash(data: certDER))
    )
    #expect(!store.writeReceipt(receipt, now: { now }))
    #expect(store.writeLease(lease, now: { now }) == .written)
    #expect(!store.writeReceipt(wrongDigestReceipt, now: { now }))
    #expect(store.writeReceipt(receipt, now: { now }))
    // Second writeReceipt before takeReceipt must refuse overwrite.
    #expect(!store.writeReceipt(receipt, now: { now }))
    // Exact expiry boundary refuses takeReceipt.
    #expect(store.takeReceipt(leaseID: lease.leaseID, now: { expiresAt }) == nil)

    // Separate store instances per iteration open distinct flock file descriptors.
    let wins = OSAllocatedUnfairLock(initialState: [WebEidFreshPinReceipt]())
    DispatchQueue.concurrentPerform(iterations: Self.concurrentConsumerCount) { _ in
      let independentStore = WebEidFreshPinLeaseStore(directory: dir)
      if let taken = independentStore.takeReceipt(leaseID: lease.leaseID, now: { now }) {
        wins.withLock { $0.append(taken) }
      }
    }
    let winners = wins.withLock { $0 }
    #expect(winners.count == 1)
    let claimed = try #require(winners.first)
    #expect(claimed.matches(lease: lease, signature: sig, certificateDER: certDER))
    #expect(!claimed.matches(lease: otherIDLease, signature: sig, certificateDER: certDER))
    #expect(!claimed.matches(lease: otherDigestLease, signature: sig, certificateDER: certDER))
    #expect(!claimed.matches(lease: lease, signature: Data([0x00]), certificateDER: certDER))
    #expect(!claimed.matches(lease: lease, signature: sig, certificateDER: Data([0x00])))
    #expect(!store.writeReceipt(receipt, now: { now }))
  }
}
