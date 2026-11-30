// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

#if canImport(Darwin)
  import Darwin
#endif

/// Single-use, epoch-checked, mTLS-isolated, and auto-expiring leased PIN candidate tests.
@Suite("Web eID leased candidate isolation")
internal struct WebEidLeasedCandidateTests {
  private static let digits = "1234"
  private static let otherDigits = "654321"
  private static let leaseTtlSeconds: TimeInterval = 60
  private static let shortAutoExpirySeconds: TimeInterval = 0.15
  private static let autoExpiryPollMilliseconds: UInt64 = 25
  private static let autoExpiryMaxPolls = 80

  private static func serial(_ value: String) throws -> ChipSerial {
    try #require(ChipSerial(value: value))
  }

  @Test("Leased candidates isolate bidirectionally from mTLS and enforce single-use")
  internal func leasedCandidateBidirectionalIsolationAndSingleUse() throws {
    let memory = Pin1Memory()
    let cardA = try Self.serial("SYNTHETIC-A")
    let leaseLive = UUID()
    let now = Date()
    let nfcEpoch = memory.recordContactlessAcquisition(serial: cardA)

    // Reverse isolation: leased Web eID candidate is invisible to unleased mTLS checkout.
    let liveTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: leaseLive,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds), contactlessEpoch: nfcEpoch
    )
    #expect(memory.stageLeasedCandidate(digits: Self.otherDigits, for: liveTarget, now: now))
    #expect(!memory.holdsUnleasedCandidate(serial: cardA, forContactlessEpoch: nfcEpoch))
    let leakedCandidate = present(
      memory.checkoutCandidate(serial: cardA, forContactlessEpoch: nfcEpoch)
    )
    let leakedAccepted = present(
      memory.checkoutAccepted(serial: cardA, forContactlessEpoch: nfcEpoch)
    )
    #expect(!leakedCandidate && !leakedAccepted)

    // Forward isolation: unleased and leased candidates never disturb one another.
    #expect(
      memory.stageCandidate(
        digits: Self.digits, serial: cardA, operationID: UUID(), forContactlessEpoch: nfcEpoch
      )
    )
    let wrongLease = present(
      memory.takeLeasedCandidate(
        serial: cardA, leaseID: UUID(), forContactlessEpoch: nfcEpoch, now: now
      )
    )
    let firstTake = present(
      memory.takeLeasedCandidate(
        serial: cardA, leaseID: leaseLive, forContactlessEpoch: nfcEpoch, now: now
      )
    )
    let secondTake = present(
      memory.takeLeasedCandidate(
        serial: cardA, leaseID: leaseLive, forContactlessEpoch: nfcEpoch, now: now
      )
    )
    #expect(!wrongLease && firstTake && !secondTake)
    #expect(memory.holdsUnleasedCandidate(serial: cardA, forContactlessEpoch: nfcEpoch))
  }

  @Test("Leased candidates reject expired inputs, clamp distantFuture TTL, and check epochs")
  internal func leasedCandidateClampingAndEpochChecks() throws {
    let memory = Pin1Memory()
    let cardA = try Self.serial("SYNTHETIC-A")
    let leaseClamped = UUID()
    let now = Date()
    let nfcEpoch = memory.recordContactlessAcquisition(serial: cardA)

    let expiredTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: UUID(),
      expiresAt: now, contactlessEpoch: nfcEpoch
    )
    #expect(!memory.stageLeasedCandidate(digits: Self.otherDigits, for: expiredTarget, now: now))
    let clampedTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: leaseClamped,
      expiresAt: .distantFuture, contactlessEpoch: nfcEpoch
    )
    #expect(memory.stageLeasedCandidate(digits: Self.otherDigits, for: clampedTarget, now: now))
    let pastMax = now.addingTimeInterval(
      WebEidValues.maximumBridgeTimeoutSeconds + WebEidValues.responseDeliveryGraceSeconds + 1
    )
    let tookExpired = present(
      memory.takeLeasedCandidate(
        serial: cardA, leaseID: leaseClamped, forContactlessEpoch: nfcEpoch, now: pastMax
      )
    )
    #expect(!tookExpired)

    // Reader insertion rejects both stale NFC staging and nil-epoch take of an NFC candidate.
    let staleTakeID = UUID()
    let beforeReader = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: staleTakeID,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds), contactlessEpoch: nfcEpoch
    )
    #expect(memory.stageLeasedCandidate(digits: Self.otherDigits, for: beforeReader, now: now))
    _ = memory.recordReaderInsertion(serial: cardA)
    let staleNilEpochTake = present(
      memory.takeLeasedCandidate(serial: cardA, leaseID: staleTakeID, now: now)
    )
    #expect(!staleNilEpochTake)
    let staleTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: UUID(),
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds), contactlessEpoch: nfcEpoch
    )
    #expect(!memory.stageLeasedCandidate(digits: Self.otherDigits, for: staleTarget, now: now))
  }

  @Test("Short-TTL leased candidate zeroizes automatically while idle")
  internal func leasedCandidateIdleAutoExpiry() async throws {
    let memory = Pin1Memory()
    let cardA = try Self.serial("SYNTHETIC-A")
    let leaseShort = UUID()
    let nfcEpoch = memory.recordContactlessAcquisition(serial: cardA)
    let shortStart = Date()
    let shortTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: leaseShort,
      expiresAt: shortStart.addingTimeInterval(Self.shortAutoExpirySeconds),
      contactlessEpoch: nfcEpoch
    )
    #expect(
      memory.stageLeasedCandidate(digits: Self.otherDigits, for: shortTarget, now: shortStart)
    )
    var cleared = false
    for _ in 0..<Self.autoExpiryMaxPolls {
      if !memory.holdsLeasedCandidate(
        serial: cardA, leaseID: leaseShort, forContactlessEpoch: nfcEpoch, now: .distantPast
      ) {
        cleared = true
        break
      }
      try await Task.sleep(for: .milliseconds(Self.autoExpiryPollMilliseconds))
    }
    #expect(cleared)
  }

  private func present(_ candidate: consuming Pin1?) -> Bool {
    if let value = candidate {
      _ = value
      return true
    }
    return false
  }
}
