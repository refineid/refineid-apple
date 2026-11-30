// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation
  import LocalAuthentication
  import notify

  /// Active-operation coordination, single-clock monotonic deadline scheduling
  /// and adjudication, worker-in-flight drain tracking, lease revocation, and
  /// `(requestId, origin, tabId)`-bound early/live cancellation for native iOS Web eID.
  extension SafariWebExtensionHandler {
    internal typealias NativeAuthKey = WebEidNativeAuthCoordinator<ActiveNativeAuth>.Key
    internal typealias NativeAuthClaimOutcome =
      WebEidNativeAuthCoordinator<ActiveNativeAuth>.ClaimOutcome

    /// Immutable per-request values; `NSExtensionContext` is completed at most once.
    internal struct IOSTokenAuthRequest: @unchecked Sendable {
      internal let command: WebEidCommand
      internal let origin: WebEidOrigin
      internal let challengeNonce: String
      internal let timeoutSeconds: TimeInterval
      internal let tabId: Int?
      internal let requestId: String?
      internal let extensionContext: NSExtensionContext
    }

    /// Mutable timeout task and active lease ID are guarded by `stateLock`;
    /// `WebEidCompletionGate` and `LAContext.invalidate()` are thread-safe;
    /// `NSExtensionContext` is completed at most once on main.
    internal final class ActiveNativeAuth: @unchecked Sendable {
      internal let authID = UUID()
      internal let key: NativeAuthKey?
      internal let authContext: LAContext
      internal let gate: WebEidCompletionGate
      internal let extensionContext: NSExtensionContext
      private let stateLock = NSLock()
      private var timeoutTask: Task<Void, Never>?
      private var activeLeaseID: UUID?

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

      /// Schedules timeout on the exact same monotonic `ContinuousClock` and
      /// absolute `gate.deadline` used for completion adjudication.
      internal func armTimeout(onTimeout: @escaping @Sendable () -> Void) {
        let deadline = gate.deadline
        let task = Task.detached(priority: .userInitiated) {
          do {
            try await Task.sleep(until: deadline, clock: .continuous)
          } catch {
            return
          }
          guard !Task.isCancelled else { return }
          onTimeout()
        }
        stateLock.lock()
        let shouldKeep = !gate.isFinished
        if shouldKeep {
          timeoutTask = task
        }
        stateLock.unlock()
        if !shouldKeep {
          task.cancel()
        }
      }

      internal func cancelTimeout() {
        stateLock.lock()
        let existing = timeoutTask
        timeoutTask = nil
        stateLock.unlock()
        existing?.cancel()
      }

      internal func setActiveLeaseID(_ leaseID: UUID) {
        stateLock.lock()
        activeLeaseID = leaseID
        let alreadyFinished = gate.isFinished
        stateLock.unlock()
        if alreadyFinished {
          revokeActiveLease()
        }
      }

      internal func clearActiveLeaseID(_ leaseID: UUID) {
        stateLock.lock()
        if activeLeaseID == leaseID {
          activeLeaseID = nil
        }
        stateLock.unlock()
      }

      /// Atomically marks any live lease revoked, retaining `activeLeaseID` if
      /// the store reports a transient storage failure so a subsequent attempt
      /// or worker exit still has the handle.
      internal func revokeActiveLease() {
        stateLock.lock()
        let leaseID = activeLeaseID
        stateLock.unlock()
        guard let leaseID else { return }
        var result = WebEidFreshPinLeaseStore.shared.revokeLease(leaseID: leaseID)
        if result == .storageFailure {
          result = WebEidFreshPinLeaseStore.shared.revokeLease(leaseID: leaseID)
        }
        if result == .revoked || result == .notFound {
          clearActiveLeaseID(leaseID)
        }
      }

      internal func claimIfWithinDeadline() -> WebEidCompletionGate.Decision {
        let decision = gate.claimIfWithinDeadline()
        if decision != .alreadyClaimed {
          cancelTimeout()
        }
        return decision
      }

      internal func claimCancellation() -> WebEidCompletionGate.Decision {
        let decision = gate.claimCancellation()
        if decision != .alreadyClaimed {
          cancelTimeout()
        }
        return decision
      }

      internal func claimTimeout() -> Bool {
        let claimed = gate.claimTimeout()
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
      let keyHash = WebEidFreshPinLease.cancellationKeyHash(
        requestId: requestId,
        origin: origin,
        tabId: tabId
      )
      // Always persist a bounded cross-process cancellation tombstone and revoke
      // any matching active lease on disk so cancellation delivered to a second
      // Safari extension process blocks discovery/lease-publish/handoff too.
      let revokedDiskCount = WebEidFreshPinLeaseStore.shared.recordCancellation(
        cancellationKeyHash: keyHash
      )
      notify_post(WebEidValues.cancelNotification)
      // `coordinator.cancel(key:)` atomically clears the active slot while
      // keeping `inFlightWorkerID` draining so new requests hand off instead of
      // failing with `actionPending`.
      guard let matched = Self.coordinator.cancel(key: key) else {
        return revokedDiskCount > 0
      }
      // Claim the completion gate before revoking the lease so a racing
      // `setActiveLeaseID` sees `gate.isFinished == true` and also revokes it.
      switch matched.claimCancellation() {
      case .alreadyClaimed:
        return false

      case .timedOut:
        matched.authContext.invalidate()
        matched.revokeActiveLease()
        Self.traceDebug(.iosSecKeyAuth(errorCode: .userTimeout))
        Self.completeError(
          matched.extensionContext,
          code: .userTimeout,
          message: "Timed out waiting for user confirmation"
        )
        return false

      case .proceed:
        matched.authContext.invalidate()
        matched.revokeActiveLease()
        Self.traceDebug(.iosSecKeyAuth(errorCode: .userCancelled))
        Self.completeError(
          matched.extensionContext,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )
        return true
      }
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
