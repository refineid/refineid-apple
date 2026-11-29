// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation
import Testing

@testable import CardCore

#if canImport(Darwin)
  import Darwin
  import os
#endif

/// Immutable per-ceremony fresh-PIN lease persistence, exclusive publication,
/// atomic concurrent single-use receipt consumption, and `Pin1Memory` isolation.
@Suite("Web eID fresh-PIN lease, receipt, and candidate isolation")
internal struct WebEidFreshPinLeaseTests {
  private static let digits = "1234"
  private static let otherDigits = "654321"
  private static let leaseTtlSeconds: TimeInterval = 60
  private static let expiredOffsetSeconds: TimeInterval = -5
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

  @Test("Per-ceremony leases enforce exclusive write, 0600 permissions, and no unlink on read")
  internal func exclusiveLeasesPermissionsAndExpiration() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digestA = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let expired = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digestA,
      expiresAt: now.addingTimeInterval(Self.expiredOffsetSeconds)
    )
    #expect(!store.writeLease(expired, now: now))

    let leaseOne = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digestA,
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

    let later = now.addingTimeInterval(Self.leaseTtlSeconds + 1)
    #expect(store.inspectLeases(matchingDigest: digestA, now: later) == .empty)
    #expect(FileManager.default.fileExists(atPath: fileURL.path))
  }

  @Test("Revoking one lease preserves digest binding while leaving sibling leases active")
  internal func revokingLeasePreservesDigestBindingAndLeavesSiblings() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digestA = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let digestB = Data([0x11, 0x22, 0x33, 0x44])
    let leaseOne = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digestA,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    let leaseTwo = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digestB,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(leaseOne, now: now))
    #expect(store.writeLease(leaseTwo, now: now))

    let snap = store.inspectLeases(matchingDigest: digestA, now: now)
    #expect(snap.matchedLease == leaseOne)
    #expect(snap.activeLeaseIDs == Set([leaseOne.leaseID, leaseTwo.leaseID]))
    #expect(store.isLeaseActive(leaseID: leaseOne.leaseID, matchingDigest: digestA, now: now))
    #expect(!store.isLeaseActive(leaseID: leaseOne.leaseID, matchingDigest: digestB, now: now))

    #expect(store.revokeLease(leaseID: leaseOne.leaseID))
    #expect(!store.isLeaseActive(leaseID: leaseOne.leaseID, matchingDigest: digestA, now: now))
    let revokedSnap = store.inspectLeases(matchingDigest: digestA, now: now)
    #expect(revokedSnap.matchedRevokedLease)
    #expect(revokedSnap.matchedLease == nil)

    store.removeLease(leaseID: leaseOne.leaseID)
    #expect(store.isLeaseActive(leaseID: leaseTwo.leaseID, matchingDigest: digestB, now: now))
  }

  @Test("Corrupt sibling lease, filename/ID mismatch, and duplicate digest all withhold match")
  internal func corruptSiblingMismatchAndAmbiguityWithholdMatch() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digest = Data([0x42, 0x43, 0x44])
    let validLease = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(validLease, now: now))

    let corruptURL = Self.leaseURL(in: dir, leaseID: UUID())
    try Data("not-json".utf8).write(to: corruptURL)
    #expect(chmod(corruptURL.path, mode_t(WebEidValues.bridgeFilePermissions)) == 0)
    let mixedSnap = store.inspectLeases(matchingDigest: digest, now: now)
    #expect(mixedSnap.hasIncompleteInspection)
    #expect(mixedSnap.matchedLease == nil)
    try FileManager.default.removeItem(at: corruptURL)

    let wrongNameURL = Self.leaseURL(in: dir, leaseID: UUID())
    try JSONEncoder().encode(validLease).write(to: wrongNameURL)
    #expect(chmod(wrongNameURL.path, mode_t(WebEidValues.bridgeFilePermissions)) == 0)
    let mismatchSnap = store.inspectLeases(matchingDigest: digest, now: now)
    #expect(mismatchSnap.hasIncompleteInspection)
    #expect(mismatchSnap.matchedLease == nil)
    try FileManager.default.removeItem(at: wrongNameURL)

    let secondLease = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(secondLease, now: now))
    let dupSnap = store.inspectLeases(matchingDigest: digest, now: now)
    #expect(!dupSnap.hasIncompleteInspection)
    #expect(dupSnap.hasActiveLease)
    #expect(dupSnap.matchedLease == nil)
  }

  @Test("Receipt is exclusive, validates all 4 bindings, and allows only one concurrent consumer")
  internal func receiptBindingsAndConcurrentSingleUseRace() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let digest = Data([0x01, 0x02, 0x03, 0x04])
    let signature = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let certDER = Data([0x30, 0x82, 0x01, 0x00])
    let expiresAt = Date().addingTimeInterval(Self.leaseTtlSeconds)
    let lease = WebEidFreshPinLease(leaseID: UUID(), signingDigest: digest, expiresAt: expiresAt)
    let wrongID = WebEidFreshPinLease(leaseID: UUID(), signingDigest: digest, expiresAt: expiresAt)
    let wrongDigest = WebEidFreshPinLease(
      leaseID: lease.leaseID,
      signingDigest: Data([0x09, 0x08]),
      expiresAt: expiresAt
    )
    let receipt = WebEidFreshPinReceipt(
      leaseID: lease.leaseID,
      signingDigest: digest,
      signature: signature,
      certificateSHA256: Data(SHA256.hash(data: certDER))
    )
    #expect(store.writeReceipt(receipt))
    #expect(!store.writeReceipt(receipt))

    let wins = OSAllocatedUnfairLock(initialState: [WebEidFreshPinReceipt]())
    DispatchQueue.concurrentPerform(iterations: Self.concurrentConsumerCount) { _ in
      if let taken = store.takeReceipt(leaseID: lease.leaseID) {
        wins.withLock { $0.append(taken) }
      }
    }
    let winners = wins.withLock { $0 }
    #expect(winners.count == 1)
    let claimed = try #require(winners.first)
    #expect(claimed.matches(lease: lease, signature: signature, certificateDER: certDER))
    #expect(!claimed.matches(lease: wrongID, signature: signature, certificateDER: certDER))
    #expect(!claimed.matches(lease: wrongDigest, signature: signature, certificateDER: certDER))
    #expect(!claimed.matches(lease: lease, signature: Data([0x00]), certificateDER: certDER))
    #expect(!claimed.matches(lease: lease, signature: signature, certificateDER: Data([0x00])))
  }

  @Test("Leased candidates stay isolated and reader removal re-enables contactless NFC commits")
  internal func leasedIsolationAndReaderToNfcTransition() throws {
    let memory = Pin1Memory()
    let cardA = try Self.serial("SYNTHETIC-A")
    let cardB = try Self.serial("SYNTHETIC-B")
    let leaseLive = UUID()
    let now = Date()
    let liveExpiry = now.addingTimeInterval(Self.leaseTtlSeconds)

    #expect(
      memory.stageLeasedCandidate(
        digits: Self.otherDigits, serial: cardA, operationID: UUID(),
        leaseID: leaseLive, expiresAt: liveExpiry
      )
    )
    #expect(!memory.holdsAccepted(serial: cardA))
    #expect(!memory.holdsUnleasedCandidate(serial: cardA))
    let hasAccepted = present(memory.checkoutAccepted(serial: cardA))
    #expect(!hasAccepted)
    let hasWrongCard = present(
      memory.takeLeasedCandidate(serial: cardB, leaseID: leaseLive, now: now)
    )
    #expect(!hasWrongCard)

    let insertion = memory.recordReaderInsertion(serial: cardA)
    #expect(!memory.holdsLeasedCandidate(serial: cardA, leaseID: leaseLive, now: now))
    memory.clear(serial: cardA, forReaderInsertion: insertion)

    let maybeAcceptance = memory.acceptance(
      of: Self.pin(Self.digits), serial: cardA, after: .verified, owner: Pin1Memory.Owner()
    )
    let nfcAcceptance = try #require(maybeAcceptance)
    memory.commit(nfcAcceptance)
    #expect(memory.holdsAccepted(serial: cardA))
  }

  @Test("Expired leased candidate purge keeps live leases and accepted mTLS PIN intact")
  internal func expiredLeasedPurgePreservesLiveAndAccepted() throws {
    let memory = Pin1Memory()
    let cardA = try Self.serial("SYNTHETIC-A")
    let leaseLive = UUID()
    let leaseExpired = UUID()
    let now = Date()
    let maybeAcceptance = memory.acceptance(
      of: Self.pin(Self.digits), serial: cardA, after: .verified, owner: Pin1Memory.Owner()
    )
    memory.commit(try #require(maybeAcceptance))

    #expect(
      memory.stageLeasedCandidate(
        digits: Self.otherDigits, serial: cardA, operationID: UUID(),
        leaseID: leaseLive, expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
      )
    )
    #expect(
      memory.stageLeasedCandidate(
        digits: Self.otherDigits, serial: cardA, operationID: UUID(),
        leaseID: leaseExpired, expiresAt: now.addingTimeInterval(Self.expiredOffsetSeconds)
      )
    )
    memory.purgeExpiredLeasedCandidates(now: now)
    #expect(!memory.holdsLeasedCandidate(serial: cardA, leaseID: leaseExpired, now: now))
    #expect(memory.holdsLeasedCandidate(serial: cardA, leaseID: leaseLive, now: now))
    let firstTake = present(memory.takeLeasedCandidate(serial: cardA, leaseID: leaseLive, now: now))
    let secondTake = present(
      memory.takeLeasedCandidate(serial: cardA, leaseID: leaseLive, now: now)
    )
    #expect(firstTake && !secondTake)
    #expect(memory.holdsAccepted(serial: cardA))
  }
}
