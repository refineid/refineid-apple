// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import os

/// Single-winner completion gate that adjudicates monotonic deadline expiry
/// and completion ownership atomically under one lock.
public final class WebEidCompletionGate: Sendable {
  /// Atomic decision when a worker attempts to complete or hand off.
  public enum Decision: Equatable, Sendable {
    case alreadyClaimed
    case proceed(remainingSeconds: TimeInterval)
    case timedOut
  }

  private static let attosecondsPerSecond = 1e18

  /// Monotonic deadline for the operation.
  public let deadline: ContinuousClock.Instant

  private let finished = OSAllocatedUnfairLock(initialState: false)

  /// Whether any outcome has already claimed this gate.
  public var isFinished: Bool {
    finished.withLock { $0 }
  }

  /// Creates a completion gate expiring at `deadline`.
  public init(deadline: ContinuousClock.Instant) {
    self.deadline = deadline
  }

  /// Remaining seconds until `deadline` at `now` (may be negative after expiry).
  public func remainingSeconds(at now: ContinuousClock.Instant = .now) -> TimeInterval {
    let components = now.duration(to: deadline).components
    return TimeInterval(components.seconds)
      + TimeInterval(components.attoseconds) / Self.attosecondsPerSecond
  }

  /// Atomically adjudicates deadline expiry and completion ownership together.
  ///
  /// When `now >= deadline` and the gate is unclaimed, marks the gate finished
  /// and returns `.timedOut` so late provider errors or delayed timers cannot
  /// emit `userCancelled` or `nativeFatal` after the deadline.
  public func claimIfWithinDeadline(now: ContinuousClock.Instant = .now) -> Decision {
    finished.withLock { already -> Decision in
      guard !already else { return .alreadyClaimed }
      already = true
      let remaining = self.remainingSeconds(at: now)
      guard remaining > 0 else { return .timedOut }
      return .proceed(remainingSeconds: remaining)
    }
  }

  /// Atomically claims completion on timeout or explicit cancellation.
  public func claimTerminal() -> Bool {
    finished.withLock { already -> Bool in
      guard !already else { return false }
      already = true
      return true
    }
  }
}
