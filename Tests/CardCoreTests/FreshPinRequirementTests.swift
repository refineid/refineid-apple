// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

#if canImport(Darwin)
  import notify
  import os
#endif

/// Fresh-PIN enforcement gate tests ensuring cached PIN 1 values cannot produce
/// silent Web eID signatures.
@Suite("Fresh PIN requirement gate")
internal struct FreshPinRequirementTests {
  private static let digits = "1234"

  private static func serial(_ value: String) throws -> ChipSerial {
    try #require(ChipSerial(value: value))
  }

  private static func pin(_ digits: String) -> Pin1 {
    guard let pin = Pin1(digits: digits) else {
      fatalError("test PIN must be valid")
    }
    return pin
  }

  @Test("Triggered signal clears both accepted PIN 1 and staged candidates and suppresses commits")
  internal func triggeredSignalClearsMemoryAndSuppressesCommits() throws {
    let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    let signal = OSAllocatedUnfairLock<FreshPinRequirement.SignalCheck>(initialState: .clear)
    let gate = FreshPinRequirement(
      suppressionWindow: .seconds(10),
      initialFailClosed: false,
      now: { clock.withLock { $0 } },
      checkSignal: {
        signal.withLock { current in
          let result = current
          if current == .triggered {
            current = .clear
          }
          return result
        }
      },
      cleanup: nil
    )

    let memory = Pin1Memory()
    let acceptedCard = try Self.serial("SYNTHETIC-A")
    let stagedCard = try Self.serial("SYNTHETIC-B")
    let acceptance = try #require(
      memory.acceptance(
        of: Self.pin(Self.digits),
        serial: acceptedCard,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    memory.commit(acceptance)
    #expect(memory.stageCandidate(digits: Self.digits, serial: stagedCard, operationID: UUID()))

    // Untriggered gate keeps cached PIN 1 and permits commits.
    #expect(!gate.consumeAndEnforce(on: memory))
    #expect(memory.holdsValue(serial: acceptedCard))
    #expect(memory.holdsValue(serial: stagedCard))
    #expect(gate.permitsAcceptedPinCommit())

    // Triggered gate clears both cards and suppresses commits for the window.
    signal.withLock { $0 = .triggered }
    #expect(gate.consumeAndEnforce(on: memory))
    #expect(!memory.holdsValue(serial: acceptedCard))
    #expect(!memory.holdsValue(serial: stagedCard))
    #expect(!gate.permitsAcceptedPinCommit())

    // Once the suppression window elapses, commits are permitted again.
    clock.withLock { $0 += .seconds(11) }
    #expect(gate.permitsAcceptedPinCommit())
  }

  @Test("Signal failure fails closed permanently")
  internal func signalFailureFailsClosed() throws {
    let gate = FreshPinRequirement(
      suppressionWindow: FreshPinRequirement.defaultSuppressionWindow,
      initialFailClosed: false,
      now: { ContinuousClock.now },
      checkSignal: { .failed },
      cleanup: nil
    )
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    #expect(memory.stageCandidate(digits: Self.digits, serial: card, operationID: UUID()))
    #expect(gate.consumeAndEnforce(on: memory))
    #expect(!memory.holdsValue(serial: card))
    #expect(!gate.permitsAcceptedPinCommit())
  }

  @Test("Darwin notify_post triggers FreshPinRequirement synchronously")
  internal func darwinNotifyPostTriggersGate() throws {
    let name = "fi.refineid.test.fresh-pin.\(UUID().uuidString)"
    let gate = FreshPinRequirement(notificationName: name, suppressionWindow: .seconds(5))
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    let acceptance = try #require(
      memory.acceptance(
        of: Self.pin(Self.digits),
        serial: card,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    memory.commit(acceptance)

    // Initial baseline is clear: cached PIN remains untouched until posted.
    #expect(!gate.consumeAndEnforce(on: memory))
    #expect(memory.holdsValue(serial: card))

    // Posting the Darwin notification triggers clearing on the next check.
    #expect(notify_post(name) == UInt32(NOTIFY_STATUS_OK))
    #expect(gate.consumeAndEnforce(on: memory))
    #expect(!memory.holdsValue(serial: card))
    #expect(!gate.permitsAcceptedPinCommit())
  }
}
