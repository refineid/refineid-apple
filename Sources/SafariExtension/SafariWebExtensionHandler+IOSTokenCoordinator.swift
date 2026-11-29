// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation
  import LocalAuthentication

  /// Active-operation coordination, atomic deadline-vs-completion adjudication,
  /// worker-in-flight drain tracking, and `(requestId, origin, tabId)`-bound
  /// early/live cancellation for native iOS Web eID.
  extension SafariWebExtensionHandler {
    internal typealias NativeAuthKey = WebEidNativeAuthCoordinator<ActiveNativeAuth>.Key
    internal typealias NativeAuthClaimOutcome =
      WebEidNativeAuthCoordinator<ActiveNativeAuth>.ClaimOutcome

    /// Mutable timeout work is guarded by `timeoutLock`; `WebEidCompletionGate`
    /// and `LAContext.invalidate()` are thread-safe; `NSExtensionContext` is
    /// completed at most once on main.
    internal final class ActiveNativeAuth: @unchecked Sendable {
      internal let authID = UUID()
      internal let key: NativeAuthKey?
      internal let authContext: LAContext
      internal let gate: WebEidCompletionGate
      internal let extensionContext: NSExtensionContext
      private let timeoutLock = NSLock()
      private var timeoutWork: DispatchWorkItem?

      internal var isFinished: Bool {
        gate.isFinished
      }

      internal init(
        requestId: String?,
        origin: String,
        tabId: Int?,
        authContext: LAContext,
        deadline: ContinuousClock.Instant,
        extensionContext: NSExtensionContext
      ) {
        self.key = requestId.map { value in
          NativeAuthKey(requestId: value, origin: origin, tabId: tabId)
        }
        self.authContext = authContext
        self.gate = WebEidCompletionGate(deadline: deadline)
        self.extensionContext = extensionContext
      }

      internal func armTimeout(
        seconds: TimeInterval,
        onTimeout: @escaping @Sendable () -> Void
      ) {
        let work = DispatchWorkItem(block: onTimeout)
        timeoutLock.lock()
        let shouldSchedule = !gate.isFinished
        if shouldSchedule {
          timeoutWork = work
        }
        timeoutLock.unlock()
        guard shouldSchedule else { return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
          wallDeadline: .now() + seconds,
          execute: work
        )
      }

      internal func cancelTimeout() {
        timeoutLock.lock()
        let existing = timeoutWork
        timeoutWork = nil
        timeoutLock.unlock()
        existing?.cancel()
      }

      internal func claimIfWithinDeadline() -> WebEidCompletionGate.Decision {
        let decision = gate.claimIfWithinDeadline()
        if decision != .alreadyClaimed {
          cancelTimeout()
        }
        return decision
      }

      internal func claimTerminal() -> Bool {
        let claimed = gate.claimTerminal()
        if claimed {
          cancelTimeout()
        }
        return claimed
      }

      internal func remainingTimeoutSeconds() -> TimeInterval {
        gate.remainingSeconds()
      }
    }

    private static let coordinator = WebEidNativeAuthCoordinator<ActiveNativeAuth>()

    internal static func cancelActiveNativeAuth(
      requestId: String,
      origin: String,
      tabId: Int?
    ) -> Bool {
      let key = NativeAuthKey(requestId: requestId, origin: origin, tabId: tabId)
      guard
        let matched = Self.coordinator.cancel(key: key),
        matched.claimTerminal()
      else {
        return false
      }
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
      Self.coordinator.claim(authID: active.authID, key: active.key, handle: active)
    }

    internal static func releaseActiveSlot(authID: UUID) {
      Self.coordinator.releaseActive(authID: authID)
    }

    internal static func finishWorker(authID: UUID) {
      Self.coordinator.finishWorker(authID: authID)
    }
  }

#endif
