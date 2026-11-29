// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import os

/// Single-winner completion gate that samples one monotonic `ContinuousClock`
/// inside the completion lock for every transition (completion, cancellation,
/// and timeout).
public final class WebEidCompletionGate: Sendable {
  /// Atomic decision when claiming completion or cancellation.
  public enum Decision: Equatable, Sendable {
    case alreadyClaimed
    case proceed(remainingSeconds: TimeInterval)
    case timedOut
  }

  private static let attosecondsPerSecond = 1e18

  /// Absolute monotonic deadline for the operation.
  public let deadline: ContinuousClock.Instant

  private let nowProvider: @Sendable () -> ContinuousClock.Instant
  private let finished = OSAllocatedUnfairLock(initialState: false)

  /// Whether any outcome has already claimed this gate.
  public var isFinished: Bool {
    finished.withLock { $0 }
  }

  /// Creates a completion gate expiring at `deadline`.
  public init(deadline: ContinuousClock.Instant) {
    self.deadline = deadline
    self.nowProvider = { .now }
  }

  /// Creates a completion gate with a deterministic clock for unit testing.
  internal init(
    deadline: ContinuousClock.Instant,
    now: @escaping @Sendable () -> ContinuousClock.Instant
  ) {
    self.deadline = deadline
    self.nowProvider = now
  }

  /// Remaining seconds until `deadline` using the gate's monotonic clock.
  public func remainingSeconds() -> TimeInterval {
    remainingSeconds(at: nowProvider())
  }

  /// Atomically adjudicates monotonic deadline expiry and completion ownership
  /// together, sampling the clock inside the lock.
  public func claimIfWithinDeadline() -> Decision {
    finished.withLock { already -> Decision in
      guard !already else { return .alreadyClaimed }
      already = true
      let remaining = self.remainingSeconds(at: self.nowProvider())
      guard remaining > 0 else { return .timedOut }
      return .proceed(remainingSeconds: remaining)
    }
  }

  /// Atomically adjudicates an explicit cancellation against `deadline` inside
  /// the lock so a late cancellation after expiry still delivers `.timedOut`.
  public func claimCancellation() -> Decision {
    claimIfWithinDeadline()
  }

  /// Atomically claims timeout completion only when unclaimed AND the monotonic
  /// clock has actually reached or passed `deadline`.
  public func claimTimeout() -> Bool {
    finished.withLock { already -> Bool in
      guard !already else { return false }
      guard self.remainingSeconds(at: self.nowProvider()) <= 0 else { return false }
      already = true
      return true
    }
  }

  private func remainingSeconds(at instant: ContinuousClock.Instant) -> TimeInterval {
    let components = instant.duration(to: deadline).components
    return TimeInterval(components.seconds)
      + TimeInterval(components.attoseconds) / Self.attosecondsPerSecond
  }
}
