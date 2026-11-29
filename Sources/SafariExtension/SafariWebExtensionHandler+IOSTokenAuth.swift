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
  /// When a single local RefineID authentication identity (or a uniquely active
  /// USB-C reader card) is registered in `com.apple.token`, signing directly
  /// invokes Apple's system PIN and NFC sheets on top of Safari with no app
  /// switch. Before calling `SecKeyCreateSignature`, the handler writes an
  /// immutable per-ceremony, digest-bound ``WebEidFreshPinLease`` to the shared
  /// App Group container, and refuses to release any returned signature unless
  /// `RefineIDTokenExtension` writes a matching single-use
  /// ``WebEidFreshPinReceipt`` attesting fresh-PIN authorization for that exact
  /// ceremony, digest, signature, and certificate.
  extension SafariWebExtensionHandler {
    private struct PreparedSigningInput {
      let signedPayload: Data
      let expectedDigest: Data
      let algorithm: SecKeyAlgorithm
    }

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
        Self.releaseActiveSlot(authID: active.authID)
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

    private static func runNativeAuthentication(
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      guard !active.isFinished else { return }
      guard active.remainingTimeoutSeconds() > 0 else {
        Self.completeTimeoutIfUnclaimed(active)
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

    private static func prepareSigningInput(
      for profile: CardKeyProfile,
      request: IOSTokenAuthRequest
    ) -> PreparedSigningInput? {
      let params = WebEidCrypto.authParameters(for: profile)
      guard
        let signedPayload = WebEidCrypto.authenticationSignedPayload(
          origin: request.origin,
          challengeNonce: request.challengeNonce,
          hashFunction: params.hashFunction
        ),
        let expectedDigest = WebEidCrypto.authenticationDigest(
          origin: request.origin,
          challengeNonce: request.challengeNonce,
          hashFunction: params.hashFunction
        ),
        let algorithm = WebEidCrypto.secKeyAuthenticationAlgorithm(for: params)
      else {
        return nil
      }
      return PreparedSigningInput(
        signedPayload: signedPayload,
        expectedDigest: expectedDigest,
        algorithm: algorithm
      )
    }

    private static func performNativeTokenAuthentication(
      identity: ResolvedTokenIdentity,
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      guard !active.isFinished else { return }
      let remaining = active.remainingTimeoutSeconds()
      guard remaining > 0 else {
        Self.completeTimeoutIfUnclaimed(active)
        return
      }
      guard let prepared = Self.prepareSigningInput(for: identity.profile, request: request) else {
        Self.completeErrorIfWithinDeadline(
          active: active,
          code: .nativeFatal,
          message: "Could not prepare Web eID authentication payload"
        )
        return
      }
      let lease = WebEidFreshPinLease(
        leaseID: UUID(),
        signingDigest: prepared.expectedDigest,
        expiresAt: Date().addingTimeInterval(remaining)
      )
      guard WebEidFreshPinLeaseStore.shared.writeLease(lease) else {
        Self.handoffIfUnclaimed(active: active, request: request)
        return
      }
      active.setActiveLeaseID(lease.leaseID)
      defer {
        active.clearActiveLeaseID(lease.leaseID)
        WebEidFreshPinLeaseStore.shared.removeLease(leaseID: lease.leaseID)
        WebEidFreshPinLeaseStore.shared.removeReceipt(leaseID: lease.leaseID)
      }
      guard !active.isFinished, active.remainingTimeoutSeconds() > 0 else {
        Self.completeTimeoutIfUnclaimed(active)
        return
      }
      Self.executeSecKeySignature(
        prepared: prepared,
        lease: lease,
        identity: identity,
        active: active,
        request: request
      )
    }

    private static func executeSecKeySignature(
      prepared: PreparedSigningInput,
      lease: WebEidFreshPinLease,
      identity: ResolvedTokenIdentity,
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      var cfError: Unmanaged<CFError>?
      let signature = SecKeyCreateSignature(
        identity.privateKey,
        prepared.algorithm,
        prepared.signedPayload as CFData,
        &cfError
      )
      // Consume retained error immediately so a winning timeout never leaks it.
      let signatureError = cfError?.takeRetainedValue()
      if let signatureData = signature as Data? {
        Self.verifyAndCompleteSignature(
          signatureData,
          lease: lease,
          identity: identity,
          active: active,
          request: request
        )
        return
      }
      Self.handleSecKeyFailure(signatureError, active: active, request: request)
    }

    private static func deliverTimeout(_ active: ActiveNativeAuth) {
      active.revokeActiveLease()
      active.authContext.invalidate()
      Self.traceDebug(.iosSecKeyAuth(errorCode: .userTimeout))
      Self.completeError(
        active.extensionContext,
        code: .userTimeout,
        message: "Timed out waiting for user confirmation"
      )
    }

    private static func completeTimeoutIfUnclaimed(_ active: ActiveNativeAuth) {
      active.revokeActiveLease()
      guard active.claimTimeout() else { return }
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
        Self.deliverTimeout(active)

      case .proceed(let remaining):
        Self.traceDebug(.iosSecKeyFallback)
        Self.forwardToContainingApp(
          command: request.command,
          timeoutSeconds: remaining,
          tabId: request.tabId,
          context: request.extensionContext
        )
      }
    }

    private static func verifyAndCompleteSignature(
      _ signatureData: Data,
      lease: WebEidFreshPinLease,
      identity: ResolvedTokenIdentity,
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      // Require positive single-use confirmation from RefineIDTokenExtension
      // before releasing any signature so a missed lease read or warm PIN cache
      // can never produce silent Web eID authentication.
      guard let receipt = WebEidFreshPinLeaseStore.shared.takeReceipt(leaseID: lease.leaseID) else {
        Self.handoffIfUnclaimed(active: active, request: request)
        return
      }
      guard
        receipt.matches(
          lease: lease,
          signature: signatureData,
          certificateDER: identity.certificateDER
        )
      else {
        Self.completeErrorIfWithinDeadline(
          active: active,
          code: .nativeFatal,
          message: "Fresh PIN confirmation did not match this Web eID ceremony"
        )
        return
      }
      let result = WebEidCrypto.SecKeyAuthenticationResult(
        origin: request.origin,
        challengeNonce: request.challengeNonce,
        certificateDER: identity.certificateDER,
        secKeySignature: signatureData,
        appVersion: Self.currentAppVersion()
      )
      let payload = WebEidCrypto.makeVerifiedAuthenticationResponse(from: result)
      switch active.claimIfWithinDeadline() {
      case .alreadyClaimed:
        return

      case .timedOut:
        Self.deliverTimeout(active)

      case .proceed:
        guard let payload else {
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
    }

    private static func handleSecKeyFailure(
      _ error: CFError?,
      active: ActiveNativeAuth,
      request: IOSTokenAuthRequest
    ) {
      let disposition: WebEidTokenErrorDisposition
      if let nsError = error as Error? as NSError? {
        disposition = WebEidTokenErrorDisposition.classify(nsError)
      } else {
        disposition = .nativeFatal
      }
      switch disposition {
      case .fallbackToApp:
        Self.handoffIfUnclaimed(active: active, request: request)

      case .userCancelled:
        Self.completeErrorIfWithinDeadline(
          active: active,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )

      case .nativeFatal:
        Self.completeErrorIfWithinDeadline(
          active: active,
          code: .nativeFatal,
          message: "Could not complete Web eID authentication"
        )
      }
    }
  }

#endif
