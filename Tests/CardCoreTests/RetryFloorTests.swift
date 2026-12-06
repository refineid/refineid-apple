// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Testing

@Suite
internal struct RetryFloorTests {
  @Test
  internal func unreadableFailsClosed() {
    #expect(RetryFloor.evaluate(freshReading: nil) == .refuseUnreadable)
  }

  @Test
  internal func zeroGoesToTheCard() throws {
    let reading = try #require(RetryCount(attemptsRemaining: 0))
    #expect(RetryFloor.evaluate(freshReading: reading) == .proceed)
  }

  @Test
  internal func everyCountBelowFloorRefusesWithoutBlocking() throws {
    for value in 1..<RetryFloor.minimumAttemptsToProceed {
      let reading = try #require(RetryCount(attemptsRemaining: value))
      #expect(RetryFloor.evaluate(freshReading: reading) == .refuseLowAttempts)
    }
  }

  @Test
  internal func everyCountWithinProfileFloorProceedsAndAboveLimitFailsClosed() throws {
    for value in RetryFloor.minimumAttemptsToProceed...RetryCount.pristineAllowance {
      let reading = try #require(RetryCount(attemptsRemaining: value))
      #expect(RetryFloor.evaluate(freshReading: reading) == .proceed)
    }
    for value in (RetryCount.pristineAllowance + 1)...RetryCount.maximumPlausible {
      let reading = try #require(RetryCount(attemptsRemaining: value))
      #expect(RetryFloor.evaluate(freshReading: reading) == .refuseUnreadable)
      #expect(
        PinAdmission(probe: .remaining(reading), spending: .entered)
          == .retryFloor(.refuseUnreadable))
      #expect(
        PinAdmission(probe: .remaining(reading), spending: .heldPin1)
          == .retryFloor(.refuseUnreadable))
    }
  }

  @Test
  internal func estonianProfileEnforcesThreeAttemptUpperBound() throws {
    let limit = RetryCount.estonianPristineAllowance
    for value in RetryFloor.minimumAttemptsToProceed...limit {
      let reading = try #require(RetryCount(attemptsRemaining: value))
      #expect(RetryFloor.evaluate(freshReading: reading, maximumAttempts: limit) == .proceed)
    }
    let lastAttempt = try #require(RetryCount(attemptsRemaining: RetryCount.lowAttemptCeiling))
    #expect(
      RetryFloor.evaluate(freshReading: lastAttempt, maximumAttempts: limit)
        == .refuseLowAttempts)
    let blocked = try #require(RetryCount(attemptsRemaining: 0))
    #expect(RetryFloor.evaluate(freshReading: blocked, maximumAttempts: limit) == .proceed)
    for value in (limit + 1)...RetryCount.maximumPlausible {
      let reading = try #require(RetryCount(attemptsRemaining: value))
      #expect(
        RetryFloor.evaluate(freshReading: reading, maximumAttempts: limit) == .refuseUnreadable)
      #expect(
        RetryFloor.evaluate(
          probeOutcome: .remaining(reading),
          presenting: .puk,
          maximumAttempts: limit
        ) == .refuseUnreadable)
      #expect(
        PinAdmission(
          probe: .remaining(reading),
          spending: .entered,
          pristineAllowance: limit
        ) == .retryFloor(.refuseUnreadable))
    }
    // Out-of-range PIN1 counter never blocks PUK recovery when PUK is healthy.
    let outOfRangePin = try #require(RetryCount(attemptsRemaining: limit + 1))
    let healthyPuk = try #require(RetryCount(attemptsRemaining: limit))
    #expect(
      RetryFloor.evaluate(
        probeOutcome: .remaining(outOfRangePin),
        presenting: .pin1,
        maximumAttempts: limit
      ) == .refuseUnreadable)
    #expect(
      RetryFloor.evaluate(
        probeOutcome: .remaining(healthyPuk),
        presenting: .puk,
        maximumAttempts: limit
      ) == .proceed)
  }

  @Test
  internal func floorIsAboveTheLastAttempt() {
    // The invariant behind the numbers: the floor must keep the last
    // attempt out of reach so RefineID can never consume it and block a card.
    #expect(RetryFloor.minimumAttemptsToProceed >= 2)
  }

  @Test
  internal func probeOutcomeUsesOnlyThatCredential() throws {
    let safe = try #require(
      RetryCount(attemptsRemaining: RetryFloor.minimumAttemptsToProceed))
    #expect(RetryFloor.evaluate(probeOutcome: .remaining(safe)) == .proceed)
    #expect(RetryFloor.evaluate(probeOutcome: .locked) == .proceed)
    #expect(RetryFloor.evaluate(probeOutcome: .noInformation) == .refuseUnreadable)
    #expect(RetryFloor.evaluate(probeOutcome: .other(0x6A88)) == .refuseUnreadable)
    #expect(RetryFloor.evaluate(probeOutcome: .verified) == .proceed)
  }
}
