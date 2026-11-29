// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if os(iOS)
  import notify
#endif

/// Cross-process fresh-PIN fence signal polled synchronously inside ``Pin1Memory``.
///
/// On iOS, native in-Safari Web eID `authenticate` has no Safari certificate
/// picker; Apple's system PIN sheet (`LAContext.localizedReason`) is the
/// trusted per-request origin confirmation. The Safari extension posts
/// ``WebEidValues/freshPinBeginNotification`` before `SecKeyCreateSignature`
/// and ``WebEidValues/freshPinEndNotification`` in `defer` afterward.
///
/// On macOS this fence is a no-op because macOS Web eID always runs through
/// `RefineID.app`'s own confirmation sheet rather than `SecKeyCreateSignature`.
internal final class FreshPinFence: Sendable {
  internal enum SignalCheck: Equatable, Sendable {
    case clear
    case failed
    case triggered
  }

  /// Safety upper bound if the Safari extension crashes before posting `end`,
  /// matching the maximum Web eID interaction timeout.
  internal static let maximumFenceDuration: Duration = .seconds(
    Int64(WebEidValues.maximumBridgeTimeoutSeconds)
  )

  internal let maximumFenceDuration: Duration
  internal let initialFailClosed: Bool
  internal let now: @Sendable () -> ContinuousClock.Instant
  internal let checkBegin: @Sendable () -> SignalCheck
  internal let checkEnd: @Sendable () -> SignalCheck
  private let cleanup: (@Sendable () -> Void)?

  #if os(iOS)
    /// Registers a Darwin `notify_register_check` pair and primes both
    /// baselines so only subsequent posts report `.triggered`.
    internal convenience init(
      beginNotificationName: String,
      endNotificationName: String,
      maximumFenceDuration: Duration
    ) {
      let beginToken = Self.registerAndPrime(beginNotificationName)
      let endToken = Self.registerAndPrime(endNotificationName)
      if let beginToken, let endToken {
        self.init(
          maximumFenceDuration: maximumFenceDuration,
          initialFailClosed: false,
          now: { ContinuousClock.now },
          checkBegin: { Self.poll(token: beginToken) },
          checkEnd: { Self.poll(token: endToken) },
          cleanup: {
            _ = notify_cancel(beginToken)
            _ = notify_cancel(endToken)
          }
        )
      } else {
        if let beginToken { _ = notify_cancel(beginToken) }
        if let endToken { _ = notify_cancel(endToken) }
        self.init(
          maximumFenceDuration: maximumFenceDuration,
          initialFailClosed: true,
          now: { ContinuousClock.now },
          checkBegin: { .failed },
          checkEnd: { .failed },
          cleanup: nil
        )
      }
    }
  #endif

  internal init(
    maximumFenceDuration: Duration,
    initialFailClosed: Bool,
    now: @escaping @Sendable () -> ContinuousClock.Instant,
    checkBegin: @escaping @Sendable () -> SignalCheck,
    checkEnd: @escaping @Sendable () -> SignalCheck,
    cleanup: (@Sendable () -> Void)?
  ) {
    self.maximumFenceDuration = maximumFenceDuration
    self.initialFailClosed = initialFailClosed
    self.now = now
    self.checkBegin = checkBegin
    self.checkEnd = checkEnd
    self.cleanup = cleanup
  }

  /// Platform default fence: Darwin `notify_check` on iOS, no-op on macOS.
  internal static func platformDefault() -> Self {
    #if os(iOS)
      return Self(
        beginNotificationName: WebEidValues.freshPinBeginNotification,
        endNotificationName: WebEidValues.freshPinEndNotification,
        maximumFenceDuration: Self.maximumFenceDuration
      )
    #else
      return Self.disabled()
    #endif
  }

  /// No-op fence used on macOS and in non-fence unit tests.
  internal static func disabled() -> Self {
    Self(
      maximumFenceDuration: Self.maximumFenceDuration,
      initialFailClosed: false,
      now: { ContinuousClock.now },
      checkBegin: { .clear },
      checkEnd: { .clear },
      cleanup: nil
    )
  }

  #if os(iOS)
    private static func registerAndPrime(_ name: String) -> Int32? {
      var token: Int32 = 0
      guard notify_register_check(name, &token) == UInt32(NOTIFY_STATUS_OK) else {
        return nil
      }
      // `notify_check` always sets 1 on the first call after registration;
      // consume the baseline so only subsequent `notify_post` calls trigger.
      var initial: Int32 = 0
      guard notify_check(token, &initial) == UInt32(NOTIFY_STATUS_OK) else {
        _ = notify_cancel(token)
        return nil
      }
      return token
    }

    private static func poll(token: Int32) -> SignalCheck {
      var changed: Int32 = 0
      guard notify_check(token, &changed) == UInt32(NOTIFY_STATUS_OK) else {
        return .failed
      }
      return changed != 0 ? .triggered : .clear
    }
  #endif

  deinit {
    cleanup?()
  }
}
