// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

#if canImport(Darwin)
  import os
#endif

/// Single-lock iOS fresh-PIN fence tests for ``Pin1Memory``.
@Suite("Pin1Memory iOS fresh-PIN fence")
internal struct Pin1MemoryFreshPinTests {
  private struct FenceHarness {
    let clock: OSAllocatedUnfairLock<ContinuousClock.Instant>
    let beginSignal: OSAllocatedUnfairLock<FreshPinFence.SignalCheck>
    let endSignal: OSAllocatedUnfairLock<FreshPinFence.SignalCheck>
    let memory: Pin1Memory
  }

  private static let digits = "1234"
  private static let otherDigits = "654321"
  private static let fenceSeconds: Int64 = 300
  private static let longCeremonyElapsedSeconds: Int64 = 60
  private static let pastDeadlineElapsedSeconds: Int64 = 301

  private static func serial(_ value: String) throws -> ChipSerial {
    try #require(ChipSerial(value: value))
  }

  private static func pin(_ digits: String) -> Pin1 {
    guard let pin = Pin1(digits: digits) else {
      fatalError("test PIN must be valid")
    }
    return pin
  }

  private static func makeHarness() -> FenceHarness {
    let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    let beginSignal = OSAllocatedUnfairLock<FreshPinFence.SignalCheck>(initialState: .clear)
    let endSignal = OSAllocatedUnfairLock<FreshPinFence.SignalCheck>(initialState: .clear)
    let fence = FreshPinFence(
      maximumFenceDuration: .seconds(Self.fenceSeconds),
      initialFailClosed: false,
      now: { clock.withLock { $0 } },
      checkBegin: {
        beginSignal.withLock { current in
          let result = current
          if current == .triggered { current = .clear }
          return result
        }
      },
      checkEnd: {
        endSignal.withLock { current in
          let result = current
          if current == .triggered { current = .clear }
          return result
        }
      },
      cleanup: nil
    )
    return FenceHarness(
      clock: clock,
      beginSignal: beginSignal,
      endSignal: endSignal,
      memory: Pin1Memory(fence: fence)
    )
  }

  private func present(_ candidate: consuming Pin1?) -> Bool {
    if let value = candidate {
      _ = value
      return true
    }
    return false
  }

  @Test("Commit observing begin trigger first clears existing accepted PIN and blocks commit")
  internal func commitObservingBeginFirstClearsExistingAcceptedPin() throws {
    let harness = Self.makeHarness()
    let existingCard = try Self.serial("SYNTHETIC-A")
    let otherCard = try Self.serial("SYNTHETIC-B")
    let existingAcceptance = try #require(
      harness.memory.acceptance(
        of: Self.pin(Self.digits),
        serial: existingCard,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    harness.memory.commit(existingAcceptance)
    #expect(harness.memory.holdsAccepted(serial: existingCard))

    // Trigger begin, then let another session's commit observe it FIRST.
    let concurrentAcceptance = try #require(
      harness.memory.acceptance(
        of: Self.pin(Self.otherDigits),
        serial: otherCard,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    harness.beginSignal.withLock { $0 = .triggered }
    harness.memory.commit(concurrentAcceptance)

    // Existing accepted PIN must be gone and the concurrent commit must be suppressed.
    #expect(!harness.memory.holdsAccepted(serial: existingCard))
    #expect(!present(harness.memory.checkoutAccepted(serial: existingCard)))
    #expect(!harness.memory.holdsAccepted(serial: otherCard))
    #expect(!present(harness.memory.checkoutAccepted(serial: otherCard)))
  }

  @Test("Fence spans long ceremony, supports fresh NFC candidate, and clears on end")
  internal func fenceSpansLongCeremonyAndClearsOnEnd() throws {
    let harness = Self.makeHarness()
    let card = try Self.serial("SYNTHETIC-A")
    #expect(harness.memory.stageCandidate(digits: Self.digits, serial: card, operationID: UUID()))

    harness.beginSignal.withLock { $0 = .triggered }
    #expect(harness.memory.syncFreshPinFence())
    #expect(!harness.memory.holdsValue(serial: card))

    // Advance 60 s (longer than any short fixed window) while ceremony is live.
    harness.clock.withLock { $0 += .seconds(Self.longCeremonyElapsedSeconds) }
    #expect(
      harness.memory.stageCandidate(digits: Self.otherDigits, serial: card, operationID: UUID())
    )
    #expect(harness.memory.holdsCandidate(serial: card))
    #expect(!harness.memory.holdsAccepted(serial: card))

    // Committing after VERIFY during the fence drops the candidate instead of caching.
    let acceptance = try #require(
      harness.memory.acceptance(
        of: Self.pin(Self.otherDigits),
        serial: card,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    harness.memory.commit(acceptance)
    #expect(!harness.memory.holdsValue(serial: card))

    // Posting end clears any orphaned candidate and re-enables caching.
    #expect(harness.memory.stageCandidate(digits: Self.digits, serial: card, operationID: UUID()))
    harness.endSignal.withLock { $0 = .triggered }
    #expect(harness.memory.syncFreshPinFence())
    #expect(!harness.memory.holdsValue(serial: card))

    harness.memory.commit(acceptance)
    #expect(harness.memory.holdsAccepted(serial: card))
  }

  @Test("Safety deadline lifts fence if end notification is never delivered")
  internal func safetyDeadlineLiftsFenceWithoutEnd() throws {
    let harness = Self.makeHarness()
    let card = try Self.serial("SYNTHETIC-A")
    harness.beginSignal.withLock { $0 = .triggered }
    #expect(harness.memory.syncFreshPinFence())

    harness.clock.withLock { $0 += .seconds(Self.pastDeadlineElapsedSeconds) }
    let acceptance = try #require(
      harness.memory.acceptance(
        of: Self.pin(Self.digits),
        serial: card,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    harness.memory.commit(acceptance)
    #expect(harness.memory.holdsAccepted(serial: card))
  }

  @Test("Fail-closed disables accepted reuse while preserving one-use NFC candidate")
  internal func failClosedDisablesAcceptedReuseWithoutErasingFreshCandidate() throws {
    let harness = Self.makeHarness()
    let acceptedCard = try Self.serial("SYNTHETIC-A")
    let nfcCard = try Self.serial("SYNTHETIC-B")
    let acceptance = try #require(
      harness.memory.acceptance(
        of: Self.pin(Self.digits),
        serial: acceptedCard,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    harness.memory.commit(acceptance)
    harness.beginSignal.withLock { $0 = .failed }

    #expect(!harness.memory.holdsAccepted(serial: acceptedCard))
    #expect(!present(harness.memory.checkoutAccepted(serial: acceptedCard)))
    // Freshly staged one-use candidate still works through the NFC field.
    let staged = harness.memory.stageCandidate(
      digits: Self.digits,
      serial: nfcCard,
      operationID: UUID()
    )
    #expect(staged)
    #expect(harness.memory.holdsCandidate(serial: nfcCard))
    #expect(present(harness.memory.checkoutCandidate(serial: nfcCard)))
    // Committing after VERIFY drops the candidate instead of caching accepted PIN.
    let nfcAcceptance = try #require(
      harness.memory.acceptance(
        of: Self.pin(Self.digits),
        serial: nfcCard,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    harness.memory.commit(nfcAcceptance)
    #expect(!harness.memory.holdsValue(serial: nfcCard))
  }
}
