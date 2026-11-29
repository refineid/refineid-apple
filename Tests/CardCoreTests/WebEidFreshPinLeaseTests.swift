// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation
import Testing

@testable import CardCore

/// Immutable per-ceremony fresh-PIN lease persistence, positive single-use
/// confirmation receipts, and same-card accepted-vs-leased `Pin1Memory` isolation.
@Suite("Web eID fresh-PIN lease, receipt, and candidate isolation")
internal struct WebEidFreshPinLeaseTests {
  private static let digits = "1234"
  private static let otherDigits = "654321"
  private static let leaseTtlSeconds: TimeInterval = 60
  private static let expiredOffsetSeconds: TimeInterval = -5
  private static let dirMask = 0o777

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

  @Test("Per-ceremony immutable leases avoid unlink races, verify permissions, and fail closed")
  internal func immutableLeaseFilesPermissionsAndFailClosedScan() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)

    let now = Date()
    let webEidDigest = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let otherDigest = Data([0x11, 0x22, 0x33, 0x44])
    let leaseOne = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: webEidDigest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    let leaseTwo = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: otherDigest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(leaseOne, now: now))
    #expect(store.writeLease(leaseTwo, now: now))

    // Verify 0700 directory and 0600 file permissions.
    let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
    let dirMode = (dirAttrs[.posixPermissions] as? Int) ?? 0
    #expect(dirMode & Self.dirMask == WebEidValues.bridgeDirectoryPermissions)
    let leaseOnePath = dir.appendingPathComponent(
      WebEidValues.freshPinLeaseFilePrefix
        + leaseOne.leaseID.uuidString
        + WebEidValues.freshPinFileSuffix
    )
    let fileAttrs = try FileManager.default.attributesOfItem(atPath: leaseOnePath.path)
    let fileMode = (fileAttrs[.posixPermissions] as? Int) ?? 0
    #expect(fileMode & Self.dirMask == WebEidValues.bridgeFilePermissions)

    // Removing leaseOne cannot delete leaseTwo, and inspectLeases matches each digest.
    let snapOne = store.inspectLeases(matchingDigest: webEidDigest, now: now)
    #expect(snapOne.matchedLease == leaseOne)
    #expect(snapOne.activeLeaseIDs == [leaseOne.leaseID, leaseTwo.leaseID])
    store.removeLease(leaseID: leaseOne.leaseID)
    #expect(store.isLeaseActive(leaseID: leaseTwo.leaseID, matchingDigest: otherDigest, now: now))
    #expect(!store.isLeaseActive(leaseID: leaseOne.leaseID, matchingDigest: webEidDigest, now: now))
    store.removeLease(leaseID: leaseTwo.leaseID)
    #expect(store.inspectLeases(now: now) == .empty)
  }

  @Test("Lease inspection never unlinks on read and fails closed on corrupt or ambiguous files")
  internal func leaseInspectionFailClosedAndNoReaderUnlink() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digest = Data([0x42, 0x43, 0x44])

    // Expired lease returns empty active set and is NOT unlinked by reader inspection.
    let expired = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.expiredOffsetSeconds)
    )
    #expect(store.writeLease(expired, now: now))
    let expiredFile = dir.appendingPathComponent(
      WebEidValues.freshPinLeaseFilePrefix
        + expired.leaseID.uuidString
        + WebEidValues.freshPinFileSuffix
    )
    let expiredSnap = store.inspectLeases(matchingDigest: digest, now: now)
    #expect(expiredSnap == .empty)
    #expect(FileManager.default.fileExists(atPath: expiredFile.path))
    store.removeLease(leaseID: expired.leaseID)

    // Corrupt lease file fails closed (`hasUnreadableOrActiveLease == true`, `matchedLease == nil`).
    let corruptURL = dir.appendingPathComponent(
      WebEidValues.freshPinLeaseFilePrefix + UUID().uuidString + WebEidValues.freshPinFileSuffix
    )
    try Data("not-json".utf8).write(to: corruptURL)
    let corruptSnap = store.inspectLeases(matchingDigest: digest, now: now)
    #expect(corruptSnap.hasUnreadableOrActiveLease)
    #expect(corruptSnap.matchedLease == nil)
    try FileManager.default.removeItem(at: corruptURL)

    // Ambiguous duplicate live leases for the same digest fail closed (`matchedLease == nil`).
    let dupA = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    let dupB = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digest,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds)
    )
    #expect(store.writeLease(dupA, now: now))
    #expect(store.writeLease(dupB, now: now))
    let ambiguousSnap = store.inspectLeases(matchingDigest: digest, now: now)
    #expect(ambiguousSnap.hasUnreadableOrActiveLease)
    #expect(ambiguousSnap.matchedLease == nil)
  }

  @Test("Positive confirmation receipt is single-use and verifies lease, digest, sig, and cert")
  internal func positiveReceiptSingleUseAndBinding() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let digest = Data([0x01, 0x02, 0x03, 0x04])
    let signature = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let certDER = Data([0x30, 0x82, 0x01, 0x00])
    let lease = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: digest,
      expiresAt: Date().addingTimeInterval(Self.leaseTtlSeconds)
    )

    // Missing receipt (e.g. token failed to read lease and signed via cache) returns nil.
    #expect(store.takeReceipt(leaseID: lease.leaseID) == nil)

    let receipt = WebEidFreshPinReceipt(
      leaseID: lease.leaseID,
      signingDigest: digest,
      signature: signature,
      certificateSHA256: Data(SHA256.hash(data: certDER))
    )
    #expect(store.writeReceipt(receipt))
    let taken = try #require(store.takeReceipt(leaseID: lease.leaseID))
    #expect(taken.matches(lease: lease, signature: signature, certificateDER: certDER))
    #expect(!taken.matches(lease: lease, signature: Data([0x00]), certificateDER: certDER))
    #expect(!taken.matches(lease: lease, signature: signature, certificateDER: Data([0x00])))
    // Single-use: a second takeReceipt returns nil.
    #expect(store.takeReceipt(leaseID: lease.leaseID) == nil)
  }

  @Test("Leased candidates stay isolated from accepted mTLS PIN on the exact same card serial")
  internal func leasedCandidatesAndAcceptedMtlsPinCoexistOnSameSerial() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    let leaseA = UUID()
    let leaseB = UUID()

    guard let rawPin = Pin1(digits: Self.digits) else {
      Issue.record("synthetic PIN must construct")
      return
    }
    let maybeAcceptance = memory.acceptance(
      of: rawPin,
      serial: card,
      after: .verified,
      owner: Pin1Memory.Owner()
    )
    let acceptance = try #require(maybeAcceptance)
    memory.commit(acceptance)

    // Staging and consuming a leased candidate for the same card never evicts accepted mTLS PIN.
    #expect(
      memory.stageLeasedCandidate(
        digits: Self.otherDigits,
        serial: card,
        operationID: UUID(),
        leaseID: leaseA
      )
    )
    #expect(
      memory.stageLeasedCandidate(
        digits: Self.otherDigits,
        serial: card,
        operationID: UUID(),
        leaseID: leaseB
      )
    )
    #expect(memory.holdsAccepted(serial: card))
    #expect(!memory.holdsUnleasedCandidate(serial: card))
    #expect(memory.holdsLeasedCandidate(serial: card, leaseID: leaseA))

    // Purging inactive leases keeps active leaseA and accepted mTLS PIN intact.
    memory.purgeLeasedCandidates(keeping: [leaseA])
    #expect(!memory.holdsLeasedCandidate(serial: card, leaseID: leaseB))
    #expect(memory.holdsLeasedCandidate(serial: card, leaseID: leaseA))
    #expect(memory.holdsAccepted(serial: card))

    // Single-use claim consumes leaseA once without touching accepted mTLS PIN.
    let firstClaim = present(memory.takeLeasedCandidate(serial: card, leaseID: leaseA))
    #expect(firstClaim)
    let secondClaim = present(memory.takeLeasedCandidate(serial: card, leaseID: leaseA))
    #expect(!secondClaim)
    #expect(memory.holdsAccepted(serial: card))
    let stillAccepted = present(memory.checkoutAccepted(serial: card))
    #expect(stillAccepted)
  }
}
