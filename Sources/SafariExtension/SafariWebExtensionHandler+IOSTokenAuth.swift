// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import CryptoTokenKit
  import Foundation
  import LocalAuthentication
  import os
  import Security

  /// Native iOS in-Safari Web eID authentication via `SecKeyCreateSignature` on
  /// published RefineID CryptoTokenKit identities (`com.apple.token`).
  ///
  /// When a single RefineID auth identity (or a uniquely active USB-C reader
  /// identity) is registered in `com.apple.token`, signing directly invokes
  /// Apple's system PIN and NFC sheets on top of Safari with no app switch.
  /// Unprimed NFC cards and ambiguous multi-card states fall back cleanly to
  /// the RefineID app handoff.
  extension SafariWebExtensionHandler {
    private struct ResolvedTokenIdentity: @unchecked Sendable {
      let certificateDER: Data
      let profile: CardKeyProfile
      let publicKey: SecKey
      let privateKey: SecKey
    }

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

    internal static func authenticateWithNativeTokenOrFallback(
      _ request: IOSTokenAuthRequest
    ) {
      Self.secKeyQueue.async {
        let authContext = LAContext()
        authContext.localizedReason = String(
          localized: "sign in to \(request.origin.value)"
        )
        guard let identity = Self.selectTokenIdentity(authContext: authContext) else {
          Self.traceDebug(.iosSecKeyFallback)
          Self.forwardToContainingApp(
            command: request.command,
            timeoutSeconds: request.timeoutSeconds,
            tabId: request.tabId,
            context: request.extensionContext
          )
          return
        }
        Self.performNativeTokenAuthentication(
          identity: identity,
          authContext: authContext,
          request: request
        )
      }
    }

    private static func selectTokenIdentity(
      authContext: LAContext
    ) -> ResolvedTokenIdentity? {
      let query: [String: Any] = [
        kSecClass as String: kSecClassIdentity,
        kSecAttrAccessGroup as String: kSecAttrAccessGroupToken as String,
        kSecMatchLimit as String: kSecMatchLimitAll,
        kSecReturnRef as String: true,
        kSecReturnAttributes as String: true,
        kSecUseAuthenticationContext as String: authContext,
      ]
      var rawResult: CFTypeRef?
      guard
        SecItemCopyMatching(query as CFDictionary, &rawResult) == errSecSuccess,
        let entries = rawResult as? [[String: Any]],
        !entries.isEmpty
      else {
        return nil
      }
      let watcher = TKTokenWatcher()
      var candidates: [WebEidTokenSelector.Candidate] = []
      var resolved: [ResolvedTokenIdentity?] = []
      for entry in entries {
        guard
          let tokenID = entry[kSecAttrTokenID as String] as? String,
          let identityRef = entry[kSecValueRef as String],
          CFGetTypeID(identityRef as CFTypeRef) == SecIdentityGetTypeID()
        else {
          continue
        }
        let secIdentity = unsafeDowncast(identityRef as AnyObject, to: SecIdentity.self)
        let item = resolveIdentity(secIdentity)
        let slotName = watcher.tokenInfo(forTokenID: tokenID)?.slotName
        let isPhysicalReader =
          slotName.map { slot in
            CardTransport.transport(forSlotNamed: slot) == .reader
          } ?? false
        candidates.append(
          WebEidTokenSelector.Candidate(
            tokenID: tokenID,
            hasPhysicalReaderSlot: isPhysicalReader,
            isSupportedProfile: item != nil
          )
        )
        resolved.append(item)
      }
      guard case .selected(let index) = WebEidTokenSelector.select(from: candidates) else {
        return nil
      }
      return resolved[index]
    }

    private static func resolveIdentity(_ identity: SecIdentity) -> ResolvedTokenIdentity? {
      var certificate: SecCertificate?
      guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate
      else {
        return nil
      }
      var privateKey: SecKey?
      guard SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess, let privateKey
      else {
        return nil
      }
      guard
        let publicKey = SecCertificateCopyKey(certificate),
        let profile = CardKeyProfile.resolve(fromPublicKey: publicKey)
      else {
        return nil
      }
      return ResolvedTokenIdentity(
        certificateDER: SecCertificateCopyData(certificate) as Data,
        profile: profile,
        publicKey: publicKey,
        privateKey: privateKey
      )
    }

    private static func currentAppVersion() -> String {
      let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      return version.flatMap { $0.isEmpty ? nil : $0 } ?? WebEidValues.compatibleProtocolVersion
    }

    private static func performNativeTokenAuthentication(
      identity: ResolvedTokenIdentity,
      authContext: LAContext,
      request: IOSTokenAuthRequest
    ) {
      let params = WebEidCrypto.authParameters(for: identity.profile)
      guard
        let signedPayload = WebEidCrypto.authenticationSignedPayload(
          origin: request.origin,
          challengeNonce: request.challengeNonce,
          hashFunction: params.hashFunction
        )
      else {
        Self.traceDebug(.iosSecKeyAuth(errorCode: .nativeFatal))
        Self.completeError(
          request.extensionContext,
          code: .nativeFatal,
          message: "Could not prepare Web eID authentication payload"
        )
        return
      }

      let finished = OSAllocatedUnfairLock(initialState: false)
      let timeoutWork = Self.scheduleAuthenticationTimeout(
        request: request,
        authContext: authContext,
        finished: finished
      )
      let algorithm = WebEidCrypto.secKeyAuthenticationAlgorithm(for: identity.profile)
      var cfError: Unmanaged<CFError>?
      let signature = SecKeyCreateSignature(
        identity.privateKey,
        algorithm,
        signedPayload as CFData,
        &cfError
      )
      timeoutWork.cancel()

      guard Self.claimCompletion(finished) else { return }
      if let signatureData = signature as Data? {
        Self.completeVerifiedSignature(signatureData, identity: identity, request: request)
        return
      }
      Self.handleSecKeyFailure(cfError?.takeRetainedValue(), request: request)
    }

    private static func scheduleAuthenticationTimeout(
      request: IOSTokenAuthRequest,
      authContext: LAContext,
      finished: OSAllocatedUnfairLock<Bool>
    ) -> DispatchWorkItem {
      let timeoutWork = DispatchWorkItem {
        guard Self.claimCompletion(finished) else { return }
        authContext.invalidate()
        Self.traceDebug(.iosSecKeyAuth(errorCode: .userTimeout))
        Self.completeError(
          request.extensionContext,
          code: .userTimeout,
          message: "Timed out waiting for user confirmation"
        )
      }
      DispatchQueue.global(qos: .userInitiated).asyncAfter(
        deadline: .now() + request.timeoutSeconds,
        execute: timeoutWork
      )
      return timeoutWork
    }

    private static func claimCompletion(_ finished: OSAllocatedUnfairLock<Bool>) -> Bool {
      finished.withLock { already -> Bool in
        guard !already else { return false }
        already = true
        return true
      }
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
        profile: identity.profile,
        publicKey: identity.publicKey,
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
        Self.traceDebug(.iosSecKeyFallback)
        Self.forwardToContainingApp(
          command: request.command,
          timeoutSeconds: request.timeoutSeconds,
          tabId: request.tabId,
          context: request.extensionContext
        )

      case .userCancelled:
        Self.traceDebug(.iosSecKeyAuth(errorCode: .userCancelled))
        Self.completeError(
          request.extensionContext,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )

      case .nativeFatal:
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
