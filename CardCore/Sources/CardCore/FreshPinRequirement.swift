// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import os

#if canImport(Darwin)
  import notify
#endif

/// Cross-process fresh-PIN enforcement gate between the iOS Safari Web eID
/// extension and the smart-card token extension.
///
/// Safari TLS client authentication relies on Apple's certificate picker for
/// per-site consent and reuses an accepted PIN 1 across rapid connections.
/// Native in-Safari Web eID `authenticate` has no Safari certificate picker:
/// Apple's PIN sheet (`LAContext.localizedReason`) is the trusted per-request
/// origin confirmation. Before calling `SecKeyCreateSignature`, the Safari
/// extension posts ``WebEidValues/freshPinRequiredNotification``; the token
/// extension checks this gate synchronously before consulting ``Pin1Memory``
/// and clears both accepted values and staged candidates, while also
/// suppressing accepted-PIN commits during a short guard window.
public final class FreshPinRequirement: Sendable {
  /// Outcome of checking the underlying cross-process signal.
  public enum SignalCheck: Equatable, Sendable {
    case clear
    case failed
    case triggered
  }

  private struct State {
    var failClosed: Bool
    var suppressCommitUntil: ContinuousClock.Instant?
  }

  private static let defaultSuppressionSeconds: Int64 = 15

  /// Duration for which accepted-PIN commits stay suppressed after a fresh-PIN
  /// request, preventing a concurrent mTLS sign from re-populating `Pin1Memory`
  /// before the Web eID signature enters `ctkd`.
  public static let defaultSuppressionWindow: Duration = .seconds(defaultSuppressionSeconds)

  /// Process-wide fresh-PIN gate bound to ``WebEidValues/freshPinRequiredNotification``.
  public static let shared = FreshPinRequirement(
    notificationName: WebEidValues.freshPinRequiredNotification
  )

  private let suppressionWindow: Duration
  private let now: @Sendable () -> ContinuousClock.Instant
  private let checkSignal: @Sendable () -> SignalCheck
  private let cleanup: (@Sendable () -> Void)?
  private let state: OSAllocatedUnfairLock<State>

  /// Creates a gate backed by Darwin `notify_register_check` / `notify_check`.
  public convenience init(
    notificationName: String,
    suppressionWindow: Duration = defaultSuppressionWindow
  ) {
    #if canImport(Darwin)
      var token: Int32 = 0
      let registered = notify_register_check(notificationName, &token) == UInt32(NOTIFY_STATUS_OK)
      var primed = false
      if registered {
        // `notify_check` always returns 1 on the very first call after registration;
        // consume that initial baseline so only subsequent posts trigger clearing.
        var initialCheck: Int32 = 0
        primed = notify_check(token, &initialCheck) == UInt32(NOTIFY_STATUS_OK)
      }
      if registered, primed {
        let capturedToken = token
        self.init(
          suppressionWindow: suppressionWindow,
          initialFailClosed: false,
          now: { ContinuousClock.now },
          checkSignal: {
            var changed: Int32 = 0
            guard notify_check(capturedToken, &changed) == UInt32(NOTIFY_STATUS_OK) else {
              return .failed
            }
            return changed != 0 ? .triggered : .clear
          },
          cleanup: {
            _ = notify_cancel(capturedToken)
          }
        )
      } else {
        if registered {
          _ = notify_cancel(token)
        }
        self.init(
          suppressionWindow: suppressionWindow,
          initialFailClosed: true,
          now: { ContinuousClock.now },
          checkSignal: { .failed },
          cleanup: nil
        )
      }
    #else
      self.init(
        suppressionWindow: suppressionWindow,
        initialFailClosed: false,
        now: { ContinuousClock.now },
        checkSignal: { .clear },
        cleanup: nil
      )
    #endif
  }

  /// Creates a deterministic gate for unit tests.
  internal init(
    suppressionWindow: Duration,
    initialFailClosed: Bool,
    now: @escaping @Sendable () -> ContinuousClock.Instant,
    checkSignal: @escaping @Sendable () -> SignalCheck,
    cleanup: (@Sendable () -> Void)?
  ) {
    self.suppressionWindow = suppressionWindow
    self.now = now
    self.checkSignal = checkSignal
    self.cleanup = cleanup
    self.state = OSAllocatedUnfairLock(
      initialState: State(failClosed: initialFailClosed, suppressCommitUntil: nil)
    )
  }

  /// Checks whether a fresh PIN was requested and clears `memory` when
  /// triggered or when the notification channel has failed closed.
  @discardableResult
  public func consumeAndEnforce(on memory: Pin1Memory) -> Bool {
    let shouldClear = state.withLock { current -> Bool in
      if current.failClosed {
        return true
      }
      switch checkSignal() {
      case .clear:
        return false

      case .triggered:
        current.suppressCommitUntil = now() + suppressionWindow
        return true

      case .failed:
        current.failClosed = true
        return true
      }
    }
    if shouldClear {
      memory.clearAll()
    }
    return shouldClear
  }

  /// Whether committing a newly accepted PIN 1 into `Pin1Memory` is permitted.
  public func permitsAcceptedPinCommit() -> Bool {
    state.withLock { current -> Bool in
      if current.failClosed {
        return false
      }
      let currentTime = now()
      switch checkSignal() {
      case .clear:
        break

      case .triggered:
        current.suppressCommitUntil = currentTime + suppressionWindow
        return false

      case .failed:
        current.failClosed = true
        return false
      }
      if let deadline = current.suppressCommitUntil, currentTime < deadline {
        return false
      }
      return true
    }
  }

  deinit {
    cleanup?()
  }
}
