// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

#if canImport(Darwin)
  import os
#endif

/// Coordinator slot/cancellation binding and single-clock atomic completion
/// gate invariants for native iOS Safari Web eID authentication.
@Suite("Web eID native coordinator and single-clock completion gate")
internal struct WebEidCoordinatorGateTests {
  private static let maxCoordinatorEntries = 2
  private static let retentionSeconds: Int64 = 10
  private static let deadlineSeconds: Int64 = 30
  private static let pastDeadlineSeconds: Int64 = 35
  private static let tabOne = 101
  private static let tabTwo = 202
  private static let concurrentRaceIterations = 24
  private static let racerBranchCount = 3

  @Test("Coordinator enforces live cancellation, drain handoff, and authID-scoped finishWorker")
  internal func coordinatorLiveCancellationDrainAndForeignFinish() {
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
    // Foreign finishWorker(authID:) must NOT clear the draining worker slot.
    coordinator.finishWorker(authID: UUID())
    #expect(
      coordinator.claim(authID: UUID(), key: nil, handle: "op-3", now: start)
        == .handoffWhileDraining
    )
    coordinator.finishWorker(authID: id1)
    #expect(coordinator.claim(authID: UUID(), key: nil, handle: "op-4", now: start) == .installed)
  }

  @Test("Coordinator keeps oldest entry when refreshing newest at capacity and enforces exact tab")
  internal func coordinatorEarlyCancelNonEvictionTabMatchingAndBoundary() {
    typealias Key = WebEidNativeAuthCoordinator<String>.Key
    let coordinator = WebEidNativeAuthCoordinator<String>(
      earlyCancelRetentionSeconds: Self.retentionSeconds,
      maxEarlyCancelEntries: Self.maxCoordinatorEntries
    )
    let start = ContinuousClock.now
    let oldestKey = Key(requestId: "req-1", origin: "https://tara.ria.ee", tabId: Self.tabOne)
    let newestKey = Key(requestId: "req-2", origin: "https://tara.ria.ee", tabId: nil)
    let nilTab = Key(requestId: "req-1", origin: "https://tara.ria.ee", tabId: nil)
    let numTab = Key(requestId: "req-2", origin: "https://tara.ria.ee", tabId: Self.tabOne)

    // Refreshing newestKey at full capacity must not evict oldestKey.
    #expect(coordinator.cancel(key: oldestKey, now: start) == nil)
    #expect(coordinator.cancel(key: newestKey, now: start + .seconds(1)) == nil)
    #expect(coordinator.cancel(key: newestKey, now: start + .seconds(2)) == nil)

    let later = start + .seconds(3)
    for wrongKey in [nilTab, numTab] {
      let authID = UUID()
      #expect(
        coordinator.claim(authID: authID, key: wrongKey, handle: "op", now: later) == .installed
      )
      coordinator.finishWorker(authID: authID)
    }

    #expect(
      coordinator.claim(authID: UUID(), key: oldestKey, handle: "op-1", now: later)
        == .earlyCancelled
    )
    #expect(
      coordinator.claim(authID: UUID(), key: newestKey, handle: "op-2", now: later)
        == .earlyCancelled
    )

    // Exact retention boundary (now == expiresAt) is pruned.
    let boundaryKey = Key(requestId: "req-3", origin: "https://tara.ria.ee", tabId: Self.tabOne)
    #expect(coordinator.cancel(key: boundaryKey, now: later) == nil)
    let exactExpiry = later + .seconds(Self.retentionSeconds)
    #expect(
      coordinator.claim(authID: UUID(), key: boundaryKey, handle: "op-3", now: exactExpiry)
        == .installed
    )
  }

  @Test("Completion gate enforces deadline inside lock for timeout and cancellation")
  internal func completionGateDeadlineAdjudication() {
    let start = ContinuousClock.now
    let clock = OSAllocatedUnfairLock(initialState: start)
    let gate = WebEidCompletionGate(
      deadline: start + .seconds(Self.deadlineSeconds),
      now: { clock.withLock { $0 } }
    )

    // Early claimTimeout before deadline is rejected without finishing the gate.
    #expect(!gate.claimTimeout())
    #expect(!gate.isFinished)

    // Exact deadline (now == deadline) yields timedOut.
    clock.withLock { $0 = start + .seconds(Self.deadlineSeconds) }
    #expect(gate.claimIfWithinDeadline() == .timedOut)
    #expect(gate.isFinished)
    #expect(!gate.claimTimeout())

    let lateCancelGate = WebEidCompletionGate(
      deadline: start + .seconds(Self.deadlineSeconds),
      now: { start + .seconds(Self.pastDeadlineSeconds) }
    )
    #expect(lateCancelGate.claimCancellation() == .timedOut)

    let earlyCancelGate = WebEidCompletionGate(
      deadline: start + .seconds(Self.deadlineSeconds),
      now: { start }
    )
    let expectedRemaining = Double(Self.deadlineSeconds)
    #expect(earlyCancelGate.claimCancellation() == .proceed(remainingSeconds: expectedRemaining))
    #expect(earlyCancelGate.claimCancellation() == .alreadyClaimed)

    let preDeadlineClock = OSAllocatedUnfairLock(initialState: start)
    let preDeadlineGate = WebEidCompletionGate(
      deadline: start + .seconds(Self.deadlineSeconds),
      now: { preDeadlineClock.withLock { $0 } }
    )
    #expect(
      preDeadlineGate.claimIfWithinDeadline() == .proceed(remainingSeconds: expectedRemaining)
    )
    #expect(preDeadlineGate.isFinished)
    #expect(preDeadlineGate.claimIfWithinDeadline() == .alreadyClaimed)
    #expect(preDeadlineGate.claimCancellation() == .alreadyClaimed)
    preDeadlineClock.withLock { $0 = start + .seconds(Self.pastDeadlineSeconds) }
    #expect(!preDeadlineGate.claimTimeout())
  }

  @Test("Completion gate allows exactly one winner under concurrent timeout, cancel, and finish")
  internal func completionGateConcurrentRaceSingleWinner() {
    let start = ContinuousClock.now
    for raceNow in [start, start + .seconds(Self.pastDeadlineSeconds)] {
      let raceGate = WebEidCompletionGate(
        deadline: start + .seconds(Self.deadlineSeconds),
        now: { raceNow }
      )
      let winners = OSAllocatedUnfairLock(initialState: 0)
      DispatchQueue.concurrentPerform(iterations: Self.concurrentRaceIterations) { index in
        let won: Bool =
          switch index % Self.racerBranchCount {
          case 0:
            raceGate.claimTimeout()
          case 1:
            raceGate.claimIfWithinDeadline() != .alreadyClaimed
          default:
            raceGate.claimCancellation() != .alreadyClaimed
          }
        if won {
          winners.withLock { $0 += 1 }
        }
      }
      #expect(winners.withLock { $0 } == 1)
    }
  }
}
