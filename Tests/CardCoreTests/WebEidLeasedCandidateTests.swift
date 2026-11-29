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
  private static let shortAutoExpirySeconds: TimeInterval = 0.08
  private static let autoExpiryPollSleepMicroseconds: useconds_t = 20_000
  private static let autoExpiryMaxPolls = 50

  private static func serial(_ value: String) throws -> ChipSerial {
    try #require(ChipSerial(value: value))
  }

  @Test("Leased candidates are single-use, epoch-checked, isolated from mTLS, and auto-expire")
  internal func leasedCandidateSingleUseEpochIsolationAndIdleExpiry() throws {
    let memory = Pin1Memory()
    let cardA = try Self.serial("SYNTHETIC-A")
    let leaseLive = UUID()
    let leaseShort = UUID()
    let now = Date()
    let nfcEpoch = memory.recordContactlessAcquisition(serial: cardA)

    #expect(
      memory.stageCandidate(
        digits: Self.digits, serial: cardA, operationID: UUID(), forContactlessEpoch: nfcEpoch
      )
    )
    let liveTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: leaseLive,
      expiresAt: now.addingTimeInterval(Self.leaseTtlSeconds), contactlessEpoch: nfcEpoch
    )
    #expect(memory.stageLeasedCandidate(digits: Self.otherDigits, for: liveTarget, now: now))
    let wrongLease = present(
      memory.takeLeasedCandidate(serial: cardA, leaseID: UUID(), now: now)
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
    #expect(memory.holdsUnleasedCandidate(serial: cardA))

    // Short-TTL leased candidate is zeroized automatically while idle.
    let shortTarget = Pin1Memory.LeasedTarget(
      serial: cardA, operationID: UUID(), leaseID: leaseShort,
      expiresAt: Date().addingTimeInterval(Self.shortAutoExpirySeconds),
      contactlessEpoch: nfcEpoch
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

    // Reader insertion rejects stale NFC candidate staging bound to the old epoch.
    _ = memory.recordReaderInsertion(serial: cardA)
    #expect(!memory.stageLeasedCandidate(digits: Self.otherDigits, for: liveTarget, now: now))
  }

  private func present(_ candidate: consuming Pin1?) -> Bool {
    if let value = candidate {
      _ = value
      return true
    }
    return false
  }
}
