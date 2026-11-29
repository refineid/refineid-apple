// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import CryptoTokenKit
  import Foundation
  import LocalAuthentication
  import notify
  import os
  import Security

  /// Native iOS in-Safari Web eID authentication via `SecKeyCreateSignature` on
  /// published local RefineID CryptoTokenKit identities (`com.apple.token`).
  ///
  /// When a single local RefineID authentication identity (or a uniquely active
  /// USB-C reader card) is registered in `com.apple.token`, signing directly
  /// invokes Apple's system PIN and NFC sheets on top of Safari with no app
  /// switch. Before signing, the handler enforces fresh PIN entry via
  /// ``WebEidValues/freshPinRequiredNotification`` so cached PIN 1 memory can
  /// never produce a silent signature without showing the verified origin.
  /// Unprimed NFC cards, remote RAPP tokens, and ambiguous multi-card states
  /// fall back cleanly to the RefineID app handoff.
  extension SafariWebExtensionHandler {
    /// Mutable completion state is guarded by `finished`; `LAContext.invalidate()`
    /// is thread-safe; `NSExtensionContext` is completed at most once on main.
    private final class ActiveNativeAuth: @unchecked Sendable {
      private static let attosecondsPerSecond = 1e18

      let authID = UUID()
      let origin: String
      let tabId: Int?
      let authContext: LAContext
      let deadline: ContinuousClock.Instant
      let extensionContext: NSExtensionContext
      let finished = OSAllocatedUnfairLock(initialState: false)

      init(
        origin: String,
        tabId: Int?,
        authContext: LAContext,
        deadline: ContinuousClock.Instant,
        extensionContext: NSExtensionContext
      ) {
        self.origin = origin
        self.tabId = tabId
        self.authContext = authContext
        self.deadline = deadline
        self.extensionContext = extensionContext
      }

      func claimCompletion() -> Bool {
        finished.withLock { already -> Bool in
          guard !already else { return false }
          already = true
          return true
        }
      }

      func remainingTimeoutSeconds() -> TimeInterval {
        let components = ContinuousClock.now.duration(to: deadline).components
        return TimeInterval(components.seconds)
          + TimeInterval(components.attoseconds) / Self.attosecondsPerSecond
      }
    }

    /// Immutable per-request values; `NSExtensionContext` is completed at most once.
    internal struct IOSTokenAuthRequest: @unchecked Sendable {
      internal let command: WebEidCommand
      internal let origin: WebEidOrigin
      internal let challengeNonce: String
      internal let timeoutSeconds: TimeInterval
      internal let tabId: Int?
      internal let extensionContext: NSExtensionContext
    }

    private static let secKeyQueue = DispatchQueue(
      label: "fi.refineid.webeid.ios-seckey",
      qos: .userInitiated
    )
    private static let activeAuth = OSAllocatedUnfairLock<ActiveNativeAuth?>(initialState: nil)

    internal static func authenticateWithNativeTokenOrFallback(
      _ request: IOSTokenAuthRequest
    ) {
      let authContext = LAContext()
      authContext.localizedReason = String(
        localized: "sign in to \(request.origin.value)"
      )
      let active = ActiveNativeAuth(
        origin: request.origin.value,
        tabId: request.tabId,
        authContext: authContext,
        deadline: ContinuousClock.now + .seconds(request.timeoutSeconds),
        extensionContext: request.extensionContext
      )
      guard Self.installActiveAuth(active) else {
        Self.traceDebug(.iosSecKeyAuth(errorCode: .actionPending))
        Self.completeError(
          request.extensionContext,
          code: .actionPending,
          message: "Another Web eID operation is already in progress"
        )
        return
      }
      let timeoutWork = Self.scheduleAuthenticationTimeout(
        active: active,
        timeoutSeconds: request.timeoutSeconds
      )
      Self.secKeyQueue.async {
        defer {
          timeoutWork.cancel()
          Self.releaseActiveAuth(authID: active.authID)
        }
        Self.runNativeAuthentication(active: active, request: request)
      }
    }

    internal static func cancelActiveNativeAuth(origin: String, tabId: Int?) {
      let matched = Self.activeAuth.withLock { slot -> ActiveNativeAuth? in
        guard let existing = slot, existing.origin == origin else { return nil }
        if let expectedTab = existing.tabId, expectedTab != tabId {
          return nil
        }
        slot = nil
        return existing
      }
      guard let matched, matched.claimCompletion() else { return }
      matched.authContext.invalidate()
      Self.traceDebug(.iosSecKeyAuth(errorCode: .userCancelled))
      Self.completeError(
        matched.extensionContext,
        code: .userCancelled,
        message: "User cancelled the Web eID request"
      )
    }

    private static func installActiveAuth(_ active: ActiveNativeAuth) -> Bool {
      Self.activeAuth.withLock { current -> Bool in
        guard current == nil else { return false }
        current = active
        return true
      }
    }

    private static func releaseActiveAuth(authID: UUID) {
      Self.activeAuth.withLock { current in
        if current?.authID == authID {
          current = nil
        }
      }
    }

    private static func runNativeAuthentication(
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      guard active.remainingTimeoutSeconds() > 0 else {
        Self.completeTimeoutIfUnclaimed(active)
        return
      }
      switch Self.selectTokenIdentity(authContext: active.authContext) {
      case .cancelled:
        guard active.claimCompletion() else { return }
        Self.traceDebug(.iosSecKeyAuth(errorCode: .userCancelled))
        Self.completeError(
          active.extensionContext,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )

      case .fallbackToApp:
        Self.handoffIfUnclaimed(active: active, request: request)

      case .selected(let identity):
        Self.performNativeTokenAuthentication(
          identity: identity,
          active: active,
          request: request
        )
      }
    }

    private static func currentAppVersion() -> String {
      let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      return version.flatMap { $0.isEmpty ? nil : $0 } ?? WebEidValues.compatibleProtocolVersion
    }

    private static func performNativeTokenAuthentication(
      identity: ResolvedTokenIdentity,
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      guard active.remainingTimeoutSeconds() > 0 else {
        Self.completeTimeoutIfUnclaimed(active)
        return
      }
      let params = WebEidCrypto.authParameters(for: identity.profile)
      guard
        let signedPayload = WebEidCrypto.authenticationSignedPayload(
          origin: request.origin,
          challengeNonce: request.challengeNonce,
          hashFunction: params.hashFunction
        )
      else {
        guard active.claimCompletion() else { return }
        Self.traceDebug(.iosSecKeyAuth(errorCode: .nativeFatal))
        Self.completeError(
          active.extensionContext,
          code: .nativeFatal,
          message: "Could not prepare Web eID authentication payload"
        )
        return
      }
      // Enforce fresh PIN prompt (showing verified origin) before signing so
      // cached PIN 1 memory can never produce a silent signature; fail closed
      // to app handoff if the notification cannot be posted.
      guard notify_post(WebEidValues.freshPinRequiredNotification) == UInt32(NOTIFY_STATUS_OK)
      else {
        Self.handoffIfUnclaimed(active: active, request: request)
        return
      }
      defer { _ = notify_post(WebEidValues.freshPinRequiredNotification) }

      let algorithm = WebEidCrypto.secKeyAuthenticationAlgorithm(for: params)
      var cfError: Unmanaged<CFError>?
      let signature = SecKeyCreateSignature(
        identity.privateKey,
        algorithm,
        signedPayload as CFData,
        &cfError
      )
      // Consume retained error immediately so a winning timeout never leaks it.
      let signatureError = cfError?.takeRetainedValue()

      if let signatureData = signature as Data? {
        guard active.claimCompletion() else { return }
        Self.completeVerifiedSignature(signatureData, identity: identity, request: request)
        return
      }
      Self.handleSecKeyFailure(signatureError, active: active, request: request)
    }

    private static func scheduleAuthenticationTimeout(
      active: ActiveNativeAuth,
      timeoutSeconds: TimeInterval
    ) -> DispatchWorkItem {
      let timeoutWork = DispatchWorkItem {
        Self.releaseActiveAuth(authID: active.authID)
        Self.completeTimeoutIfUnclaimed(active)
      }
      DispatchQueue.global(qos: .userInitiated).asyncAfter(
        deadline: .now() + timeoutSeconds,
        execute: timeoutWork
      )
      return timeoutWork
    }

    private static func completeTimeoutIfUnclaimed(_ active: ActiveNativeAuth) {
      guard active.claimCompletion() else { return }
      active.authContext.invalidate()
      Self.traceDebug(.iosSecKeyAuth(errorCode: .userTimeout))
      Self.completeError(
        active.extensionContext,
        code: .userTimeout,
        message: "Timed out waiting for user confirmation"
      )
    }

    private static func handoffIfUnclaimed(
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      let remaining = active.remainingTimeoutSeconds()
      guard remaining > 0 else {
        Self.completeTimeoutIfUnclaimed(active)
        return
      }
      guard active.claimCompletion() else { return }
      Self.traceDebug(.iosSecKeyFallback)
      Self.forwardToContainingApp(
        command: request.command,
        timeoutSeconds: remaining,
        tabId: request.tabId,
        context: request.extensionContext
      )
    }

    private static func completeVerifiedSignature(
      _ signatureData: Data,
      identity: ResolvedTokenIdentity,
      request: IOSTokenAuthRequest
    ) {
      let result = WebEidCrypto.SecKeyAuthenticationResult(
        origin: request.origin,
        challengeNonce: request.challengeNonce,
        certificateDER: identity.certificateDER,
        secKeySignature: signatureData,
        appVersion: Self.currentAppVersion()
      )
      guard let payload = WebEidCrypto.makeVerifiedAuthenticationResponse(from: result) else {
        Self.traceDebug(.iosSecKeyAuth(errorCode: .nativeFatal))
        Self.completeError(
          request.extensionContext,
          code: .nativeFatal,
          message: "Authentication signature verification failed"
        )
        return
      }
      Self.traceDebug(.iosSecKeyAuth(errorCode: nil))
      Self.complete(request.extensionContext, dictionary: payload.toDictionary())
    }

    private static func handleSecKeyFailure(
      _ error: CFError?,
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      let disposition: WebEidTokenErrorDisposition
      if let nsError = error as Error? as NSError? {
        disposition = WebEidTokenErrorDisposition.classify(
          domain: nsError.domain,
          code: nsError.code
        )
      } else {
        disposition = .nativeFatal
      }
      switch disposition {
      case .fallbackToApp:
        Self.handoffIfUnclaimed(active: active, request: request)

      case .userCancelled:
        guard active.claimCompletion() else { return }
        Self.traceDebug(.iosSecKeyAuth(errorCode: .userCancelled))
        Self.completeError(
          request.extensionContext,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )

      case .nativeFatal:
        guard active.claimCompletion() else { return }
        Self.traceDebug(.iosSecKeyAuth(errorCode: .nativeFatal))
        Self.completeError(
          request.extensionContext,
          code: .nativeFatal,
          message: "Could not complete Web eID authentication"
        )
      }
    }
  }

#endif
