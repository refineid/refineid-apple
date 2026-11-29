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
  private static let expiryAdvanceSeconds: Int64 = 15
  private static let deadlineSeconds: Int64 = 30
  private static let pastDeadlineSeconds: Int64 = 35
  private static let tabOne = 101
  private static let tabTwo = 202

  @Test("Coordinator enforces live (requestId, origin, tabId) cancellation and drain handoff")
  internal func coordinatorLiveCancellationAndDrain() {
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
    #expect(
      coordinator.claim(authID: UUID(), key: nil, handle: "op-3", now: start)
        == .handoffWhileDraining
    )
    coordinator.finishWorker(authID: id1)
    #expect(coordinator.claim(authID: UUID(), key: nil, handle: "op-4", now: start) == .installed)
  }

  @Test("Coordinator binds early cancels to full tuple and does not evict on duplicate refresh")
  internal func coordinatorEarlyCancellationBindingAndNonEviction() {
    typealias Key = WebEidNativeAuthCoordinator<String>.Key
    let coordinator = WebEidNativeAuthCoordinator<String>(
      earlyCancelRetentionSeconds: Self.retentionSeconds,
      maxEarlyCancelEntries: Self.maxCoordinatorEntries
    )
    let start = ContinuousClock.now
    let keyOne = Key(requestId: "req-1", origin: "https://tara.ria.ee", tabId: Self.tabOne)
    let keyTwo = Key(requestId: "req-2", origin: "https://tara.ria.ee", tabId: nil)
    let wrongTab = Key(requestId: "req-1", origin: "https://tara.ria.ee", tabId: Self.tabTwo)

    // Fill to capacity (2) and refresh keyOne; keyTwo must NOT be evicted.
    #expect(coordinator.cancel(key: keyOne, now: start) == nil)
    #expect(coordinator.cancel(key: keyTwo, now: start + .seconds(1)) == nil)
    #expect(coordinator.cancel(key: keyOne, now: start + .seconds(1)) == nil)

    // Wrong tab never matches keyOne.
    let wrongTabID = UUID()
    #expect(
      coordinator.claim(authID: wrongTabID, key: wrongTab, handle: "op-wrong", now: start)
        == .installed
    )
    coordinator.finishWorker(authID: wrongTabID)

    // Both keyOne and keyTwo survive and match once.
    #expect(
      coordinator.claim(authID: UUID(), key: keyTwo, handle: "op-2", now: start) == .earlyCancelled
    )
    #expect(
      coordinator.claim(authID: UUID(), key: keyOne, handle: "op-1", now: start) == .earlyCancelled
    )

    // Expired early cancel is pruned.
    let keyThree = Key(requestId: "req-3", origin: "https://tara.ria.ee", tabId: Self.tabOne)
    #expect(coordinator.cancel(key: keyThree, now: start) == nil)
    let afterExpiry = start + .seconds(Self.expiryAdvanceSeconds)
    #expect(
      coordinator.claim(authID: UUID(), key: keyThree, handle: "op-3", now: afterExpiry)
        == .installed
    )
  }

  @Test("Completion gate samples clock inside lock for late errors and late cancellations")
  internal func completionGateAdjudicatesLateErrorAndLateCancelAsTimedOut() {
    let start = ContinuousClock.now
    let clock = OSAllocatedUnfairLock(initialState: start)
    let gate = WebEidCompletionGate(
      deadline: start + .seconds(Self.deadlineSeconds),
      now: { clock.withLock { $0 } }
    )

    // Advance clock past deadline while timer is delayed -> late error yields timedOut.
    clock.withLock { $0 = start + .seconds(Self.pastDeadlineSeconds) }
    #expect(gate.claimIfWithinDeadline() == .timedOut)
    #expect(gate.isFinished)
    #expect(!gate.claimTimeout())
    #expect(gate.claimIfWithinDeadline() == .alreadyClaimed)

    // Late cancellation after deadline also yields timedOut rather than proceed.
    let cancelGate = WebEidCompletionGate(
      deadline: start + .seconds(Self.deadlineSeconds),
      now: { clock.withLock { $0 } }
    )
    #expect(cancelGate.claimCancellation() == .timedOut)
    #expect(!cancelGate.claimTimeout())

    // Before deadline -> proceeds once and blocks subsequent timeout.
    clock.withLock { $0 = start }
    let liveGate = WebEidCompletionGate(
      deadline: start + .seconds(Self.deadlineSeconds),
      now: { clock.withLock { $0 } }
    )
    if case .proceed(let remaining) = liveGate.claimIfWithinDeadline() {
      #expect(remaining > 0)
    } else {
      Issue.record("expected proceed before deadline")
    }
    #expect(!liveGate.claimTimeout())
  }
}
