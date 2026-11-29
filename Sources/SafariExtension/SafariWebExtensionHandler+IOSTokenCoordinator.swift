// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation
  import LocalAuthentication
  import os

  /// Active-operation coordination, monotonic deadlines, worker-in-flight
  /// tracking, and early/live `requestId` cancellation for native iOS Web eID.
  extension SafariWebExtensionHandler {
    internal enum NativeAuthClaimOutcome {
      case actionPending
      case earlyCancelled
      case handoffWhileDraining
      case installed
    }

    private struct CoordinatorState {
      var active: ActiveNativeAuth?
      var workerInFlight = false
      var earlyCancelled: [String: ContinuousClock.Instant] = [:]
    }

    /// Mutable completion state and timeout work are guarded by locks;
    /// `LAContext.invalidate()` is thread-safe; `NSExtensionContext` is
    /// completed at most once on main.
    internal final class ActiveNativeAuth: @unchecked Sendable {
      private static let attosecondsPerSecond = 1e18

      internal let authID = UUID()
      internal let requestId: String?
      internal let origin: String
      internal let tabId: Int?
      internal let authContext: LAContext
      internal let deadline: ContinuousClock.Instant
      internal let extensionContext: NSExtensionContext
      internal let finished = OSAllocatedUnfairLock(initialState: false)
      private let timeoutHandle = OSAllocatedUnfairLock<DispatchWorkItem?>(initialState: nil)

      internal var isFinished: Bool {
        finished.withLock { $0 }
      }

      internal init(
        requestId: String?,
        origin: String,
        tabId: Int?,
        authContext: LAContext,
        deadline: ContinuousClock.Instant,
        extensionContext: NSExtensionContext
      ) {
        self.requestId = requestId
        self.origin = origin
        self.tabId = tabId
        self.authContext = authContext
        self.deadline = deadline
        self.extensionContext = extensionContext
      }

      internal func armTimeout(
        seconds: TimeInterval,
        onTimeout: @escaping @Sendable () -> Void
      ) {
        let work = DispatchWorkItem(block: onTimeout)
        let shouldSchedule = timeoutHandle.withLock { slot -> Bool in
          guard !isFinished else { return false }
          slot = work
          return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
          deadline: .now() + seconds,
          execute: work
        )
      }

      internal func cancelTimeout() {
        let work = timeoutHandle.withLock { slot -> DispatchWorkItem? in
          let existing = slot
          slot = nil
          return existing
        }
        work?.cancel()
      }

      internal func claimCompletion() -> Bool {
        let claimed = finished.withLock { already -> Bool in
          guard !already else { return false }
          already = true
          return true
        }
        if claimed {
          cancelTimeout()
        }
        return claimed
      }

      internal func remainingTimeoutSeconds() -> TimeInterval {
        let components = ContinuousClock.now.duration(to: deadline).components
        return TimeInterval(components.seconds)
          + TimeInterval(components.attoseconds) / Self.attosecondsPerSecond
      }
    }

    private static let earlyCancelRetentionSeconds: Int64 = 60
    private static let maxEarlyCancelEntries = 32
    private static let coordinator = OSAllocatedUnfairLock(initialState: CoordinatorState())

    internal static func cancelActiveNativeAuth(
      requestId: String,
      origin: String,
      tabId: Int?
    ) -> Bool {
      let now = ContinuousClock.now
      let matched = Self.coordinator.withLock { state -> ActiveNativeAuth? in
        Self.pruneEarlyCancellations(&state.earlyCancelled, now: now)
        if let existing = state.active,
          existing.requestId == requestId,
          existing.origin == origin,
          existing.tabId == nil || existing.tabId == tabId
        {
          state.active = nil
          return existing
        }
        if state.earlyCancelled.count >= Self.maxEarlyCancelEntries,
          let oldest = state.earlyCancelled.min(by: { lhs, rhs in lhs.value < rhs.value })?.key
        {
          state.earlyCancelled.removeValue(forKey: oldest)
        }
        state.earlyCancelled[requestId] = now + .seconds(Self.earlyCancelRetentionSeconds)
        return nil
      }
      guard let matched, matched.claimCompletion() else { return false }
      matched.authContext.invalidate()
      Self.traceDebug(.iosSecKeyAuth(errorCode: .userCancelled))
      Self.completeError(
        matched.extensionContext,
        code: .userCancelled,
        message: "User cancelled the Web eID request"
      )
      return true
    }

    internal static func claimCoordinatorSlot(
      _ active: ActiveNativeAuth
    ) -> NativeAuthClaimOutcome {
      let now = ContinuousClock.now
      return Self.coordinator.withLock { state -> NativeAuthClaimOutcome in
        Self.pruneEarlyCancellations(&state.earlyCancelled, now: now)
        if let requestId = active.requestId,
          state.earlyCancelled.removeValue(forKey: requestId) != nil
        {
          return .earlyCancelled
        }
        if state.active != nil {
          return .actionPending
        }
        if state.workerInFlight {
          return .handoffWhileDraining
        }
        state.active = active
        state.workerInFlight = true
        return .installed
      }
    }

    internal static func releaseActiveSlot(authID: UUID) {
      Self.coordinator.withLock { state in
        if state.active?.authID == authID {
          state.active = nil
        }
      }
    }

    internal static func finishWorker(authID: UUID) {
      Self.coordinator.withLock { state in
        if state.active?.authID == authID {
          state.active = nil
        }
        state.workerInFlight = false
      }
    }

    private static func pruneEarlyCancellations(
      _ map: inout [String: ContinuousClock.Instant],
      now: ContinuousClock.Instant
    ) {
      map = map.filter { _, expiresAt in now < expiresAt }
    }
  }

#endif
