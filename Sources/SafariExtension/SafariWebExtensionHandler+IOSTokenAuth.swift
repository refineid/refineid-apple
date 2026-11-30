// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import CryptoTokenKit
  import Foundation
  import LocalAuthentication
  import Security

  /// Native iOS in-Safari Web eID authentication via `SecKeyCreateSignature` on
  /// published local RefineID CryptoTokenKit identities (`com.apple.token`).
  ///
  /// Delegates lease publication, positive single-use receipt verification,
  /// signature verification, and deadline adjudication to
  /// ``WebEidNativeCeremonyRunner`` so the exact production ceremony wiring is
  /// directly unit-tested in `CardCoreTests`.
  extension SafariWebExtensionHandler {
    private static let secKeyQueue = DispatchQueue(
      label: "fi.refineid.webeid.ios-seckey",
      qos: .userInitiated
    )

    internal static func authenticateWithNativeTokenOrFallback(
      _ request: IOSTokenAuthRequest
    ) {
      let authContext = LAContext()
      authContext.localizedReason = String(
        localized: "sign in to \(request.origin.value)"
      )
      let active = ActiveNativeAuth(
        requestId: request.requestId,
        origin: request.origin.value,
        tabId: request.tabId,
        authContext: authContext,
        deadline: ContinuousClock.now + .seconds(request.timeoutSeconds),
        extensionContext: request.extensionContext
      )
      guard Self.admitOrCompleteImmediately(active: active, request: request) else {
        return
      }
      active.armTimeout {
        Self.completeTimeoutIfUnclaimed(active)
      }
      Self.secKeyQueue.async {
        defer {
          active.cancelTimeout()
          Self.finishWorker(authID: active.authID)
        }
        Self.runNativeAuthentication(active: active, request: request)
      }
    }

    private static func admitOrCompleteImmediately(
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) -> Bool {
      switch Self.claimCoordinatorSlot(active) {
      case .earlyCancelled:
        Self.traceDebug(.iosSecKeyAuth(errorCode: .userCancelled))
        Self.completeError(
          request.extensionContext,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )
        return false

      case .actionPending:
        Self.traceDebug(.iosSecKeyAuth(errorCode: .actionPending))
        Self.completeError(
          request.extensionContext,
          code: .actionPending,
          message: "Another Web eID operation is already in progress"
        )
        return false

      case .handoffWhileDraining:
        Self.traceDebug(.iosSecKeyFallback)
        Self.forwardToContainingApp(
          command: request.command,
          timeoutSeconds: request.timeoutSeconds,
          tabId: request.tabId,
          context: request.extensionContext
        )
        return false

      case .installed:
        return true
      }
    }

    private static func cancellationKeyHash(for request: IOSTokenAuthRequest) -> Data? {
      request.requestId.map { requestId in
        WebEidFreshPinLease.cancellationKeyHash(
          requestId: requestId,
          origin: request.origin.value,
          tabId: request.tabId
        )
      }
    }

    private static func runNativeAuthentication(
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      guard !active.isFinished else { return }
      guard active.remainingTimeoutSeconds() > 0 else {
        Self.completeTimeoutIfUnclaimed(active)
        return
      }
      let cancelHash = Self.cancellationKeyHash(for: request)
      if WebEidFreshPinLeaseStore.shared.isCancelledOrRevoked(
        leaseID: nil,
        cancellationKeyHash: cancelHash
      ) {
        Self.completeErrorIfWithinDeadline(
          active: active,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )
        return
      }
      switch Self.selectTokenIdentity(authContext: active.authContext) {
      case .cancelled:
        Self.completeErrorIfWithinDeadline(
          active: active,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )

      case .nativeFatal:
        Self.completeErrorIfWithinDeadline(
          active: active,
          code: .nativeFatal,
          message: "Could not access RefineID signing identity"
        )

      case .fallbackToApp:
        if WebEidFreshPinLeaseStore.shared.isCancelledOrRevoked(
          leaseID: nil,
          cancellationKeyHash: cancelHash
        ) {
          Self.completeErrorIfWithinDeadline(
            active: active,
            code: .userCancelled,
            message: "User cancelled the Web eID request"
          )
          return
        }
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
      let cancellationKeyHash = request.requestId.map { requestId in
        WebEidFreshPinLease.cancellationKeyHash(
          requestId: requestId,
          origin: request.origin.value,
          tabId: request.tabId
        )
      }
      let ceremonyRequest = WebEidNativeCeremonyRunner.Request(
        origin: request.origin,
        challengeNonce: request.challengeNonce,
        certificateDER: identity.certificateDER,
        profile: identity.profile,
        appVersion: Self.currentAppVersion(),
        cancellationKeyHash: cancellationKeyHash
      )
      let dependencies = WebEidNativeCeremonyRunner.Dependencies(
        leaseStore: .shared,
        gate: active.gate,
        onLeaseInstalled: { leaseID in active.setActiveLeaseID(leaseID) },
        onLeaseCleared: { leaseID in active.clearActiveLeaseID(leaseID) }
      )
      let outcome = WebEidNativeCeremonyRunner.run(
        request: ceremonyRequest,
        dependencies: dependencies
      ) { _, signedPayload, algorithm in
        Self.signWithSecKey(identity.privateKey, algorithm: algorithm, payload: signedPayload)
      }
      Self.deliverCeremonyOutcome(outcome, active: active, request: request)
    }

    private static func signWithSecKey(
      _ privateKey: SecKey,
      algorithm: SecKeyAlgorithm,
      payload: Data
    ) -> Result<Data, NSError> {
      var cfError: Unmanaged<CFError>?
      let signature = SecKeyCreateSignature(privateKey, algorithm, payload as CFData, &cfError)
      let signatureError = cfError?.takeRetainedValue()
      if let signatureData = signature as Data? {
        return .success(signatureData)
      }
      if let nsError = signatureError as Error? as NSError? {
        return .failure(nsError)
      }
      return .failure(
        NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInternalComponent))
      )
    }

    private static func deliverCeremonyOutcome(
      _ outcome: WebEidNativeCeremonyRunner.Outcome,
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      switch outcome {
      case .alreadyClaimed:
        return

      case .timedOut:
        active.cancelTimeout()
        Self.releaseActiveSlot(authID: active.authID)
        Self.deliverTimeout(active)

      case .fallbackToApp(let remaining):
        active.cancelTimeout()
        active.authContext.invalidate()
        Self.traceDebug(.iosSecKeyFallback)
        Self.forwardToContainingApp(
          command: request.command,
          timeoutSeconds: remaining,
          tabId: request.tabId,
          context: request.extensionContext
        )

      case .error(let code, let message):
        active.cancelTimeout()
        Self.traceDebug(.iosSecKeyAuth(errorCode: code))
        Self.completeError(request.extensionContext, code: code, message: message)

      case .completed(let payload):
        active.cancelTimeout()
        Self.traceDebug(.iosSecKeyAuth(errorCode: nil))
        Self.complete(request.extensionContext, dictionary: payload.toDictionary())
      }
    }

    private static func deliverTimeout(_ active: ActiveNativeAuth) {
      // Dismiss the native PIN UI immediately before bounded lease revocation.
      active.authContext.invalidate()
      if let key = active.key {
        let cancelHash = WebEidFreshPinLease.cancellationKeyHash(
          requestId: key.requestId,
          origin: key.origin,
          tabId: key.tabId
        )
        _ = WebEidFreshPinLeaseStore.shared.recordCancellation(cancellationKeyHash: cancelHash)
      }
      active.revokeActiveLease()
      Self.traceDebug(.iosSecKeyAuth(errorCode: .userTimeout))
      Self.completeError(
        active.extensionContext,
        code: .userTimeout,
        message: "Timed out waiting for user confirmation"
      )
    }

    private static func completeTimeoutIfUnclaimed(_ active: ActiveNativeAuth) {
      guard active.claimTimeout() else { return }
      Self.releaseActiveSlot(authID: active.authID)
      Self.deliverTimeout(active)
    }

    private static func completeErrorIfWithinDeadline(
      active: ActiveNativeAuth,
      code: WebEidErrorCode,
      message: String
    ) {
      switch active.claimIfWithinDeadline() {
      case .alreadyClaimed:
        return

      case .timedOut:
        Self.releaseActiveSlot(authID: active.authID)
        Self.deliverTimeout(active)

      case .proceed:
        Self.traceDebug(.iosSecKeyAuth(errorCode: code))
        Self.completeError(active.extensionContext, code: code, message: message)
      }
    }

    private static func handoffIfUnclaimed(
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      switch active.claimIfWithinDeadline() {
      case .alreadyClaimed:
        return

      case .timedOut:
        Self.releaseActiveSlot(authID: active.authID)
        Self.deliverTimeout(active)

      case .proceed(let remaining):
        active.authContext.invalidate()
        Self.traceDebug(.iosSecKeyFallback)
        Self.forwardToContainingApp(
          command: request.command,
          timeoutSeconds: remaining,
          tabId: request.tabId,
          context: request.extensionContext
        )
      }
    }
  }

#endif
