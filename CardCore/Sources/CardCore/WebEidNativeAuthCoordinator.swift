// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import os

/// Lock-guarded single-active-slot coordinator with worker-in-flight drain
/// tracking and `(requestId, origin, tabId)`-bound early cancellation.
public final class WebEidNativeAuthCoordinator<Handle: Sendable>: Sendable {
  /// Request identity tuple used consistently for live and early cancellation.
  public struct Key: Hashable, Sendable {
    /// Extension-generated per-request identifier (`requestId`).
    public let requestId: String

    /// Canonical HTTPS website origin (`WebEidOrigin.value`).
    public let origin: String

    /// Safari tab identifier when reported by the Web Extension sender.
    public let tabId: Int?

    /// Creates a cancellation-matching request identity key.
    public init(requestId: String, origin: String, tabId: Int?) {
      self.requestId = requestId
      self.origin = origin
      self.tabId = tabId
    }
  }

  /// Outcome of attempting to install a native iOS Web eID operation.
  public enum ClaimOutcome: Equatable, Sendable {
    case actionPending
    case earlyCancelled
    case handoffWhileDraining
    case installed
  }

  private struct ActiveEntry: Sendable {
    let authID: UUID
    let key: Key?
    let handle: Handle
  }

  private struct State: Sendable {
    var active: ActiveEntry?
    var inFlightWorkerID: UUID?
    var earlyCancelled: [Key: ContinuousClock.Instant] = [:]
  }

  private let earlyCancelRetentionSeconds: Int64
  private let maxEarlyCancelEntries: Int
  private let storage = OSAllocatedUnfairLock(initialState: State())

  /// Creates a coordinator with bounded early-cancellation retention.
  public init(
    earlyCancelRetentionSeconds: Int64 = WebEidValues.earlyCancelRetentionSeconds,
    maxEarlyCancelEntries: Int = WebEidValues.maxEarlyCancelEntries
  ) {
    self.earlyCancelRetentionSeconds = earlyCancelRetentionSeconds
    self.maxEarlyCancelEntries = maxEarlyCancelEntries
  }

  /// Attempts to install `(authID, key, handle)` as the active operation.
  public func claim(
    authID: UUID,
    key: Key?,
    handle: Handle,
    now: ContinuousClock.Instant = .now
  ) -> ClaimOutcome {
    storage.withLock { state -> ClaimOutcome in
      self.pruneEarlyCancellations(&state.earlyCancelled, now: now)
      if let key, state.earlyCancelled.removeValue(forKey: key) != nil {
        return .earlyCancelled
      }
      if state.active != nil {
        return .actionPending
      }
      if state.inFlightWorkerID != nil {
        return .handoffWhileDraining
      }
      state.active = ActiveEntry(authID: authID, key: key, handle: handle)
      state.inFlightWorkerID = authID
      return .installed
    }
  }

  /// Cancels a live matching operation (returning its handle) or records a
  /// bounded early cancellation keyed by the exact `(requestId, origin, tabId)`.
  public func cancel(
    key: Key,
    now: ContinuousClock.Instant = .now
  ) -> Handle? {
    storage.withLock { state -> Handle? in
      self.pruneEarlyCancellations(&state.earlyCancelled, now: now)
      if let existing = state.active, existing.key == key {
        state.active = nil
        return existing.handle
      }
      if state.earlyCancelled[key] == nil,
        state.earlyCancelled.count >= self.maxEarlyCancelEntries,
        let oldest = state.earlyCancelled.min(by: { lhs, rhs in lhs.value < rhs.value })?.key
      {
        state.earlyCancelled.removeValue(forKey: oldest)
      }
      state.earlyCancelled[key] = now + .seconds(self.earlyCancelRetentionSeconds)
      return nil
    }
  }

  /// Clears the active slot on timeout while keeping `workerInFlight` true
  /// until the blocking worker finishes draining.
  public func releaseActive(authID: UUID) {
    storage.withLock { state in
      if state.active?.authID == authID {
        state.active = nil
      }
    }
  }

  /// Marks the worker drained and clears the active slot ONLY when `authID` matches.
  public func finishWorker(authID: UUID) {
    storage.withLock { state in
      if state.active?.authID == authID {
        state.active = nil
      }
      if state.inFlightWorkerID == authID {
        state.inFlightWorkerID = nil
      }
    }
  }

  private func pruneEarlyCancellations(
    _ map: inout [Key: ContinuousClock.Instant],
    now: ContinuousClock.Instant
  ) {
    map = map.filter { _, expiresAt in now < expiresAt }
  }
}
