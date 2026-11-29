// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation

/// Interactive Web eID card command execution (authentication, signing
/// certificate export, and qualified signing).
extension WebEidCardRunner {
  /// Expected card identity pinned when the holder confirmed the prompt.
  internal struct ExpectedCardIdentity: Sendable {
    internal let chipSerial: ChipSerial
    internal let certificateDER: Data
  }

  /// Session-scoped preflight expectations and cancellation/deadline gate.
  internal struct SessionPolicy: Sendable {
    internal static let unpinned = Self(
      expectedIdentity: nil,
      expectedChipSerial: nil,
      shouldContinue: { true }
    )

    internal let expectedIdentity: ExpectedCardIdentity?
    internal let expectedChipSerial: ChipSerial?
    internal let shouldContinue: @Sendable () -> Bool

    internal static func pinned(_ identity: ExpectedCardIdentity) -> Self {
      Self(
        expectedIdentity: identity,
        expectedChipSerial: identity.chipSerial,
        shouldContinue: { true }
      )
    }

    internal static func pinned(chipSerial: ChipSerial) -> Self {
      Self(
        expectedIdentity: nil,
        expectedChipSerial: chipSerial,
        shouldContinue: { true }
      )
    }
  }

  /// Verifies PIN 1, signs the Web eID authentication digest, and locally
  /// verifies the resulting raw signature before returning the token payload.
  internal static func executeAuthenticate(
    origin: WebEidOrigin,
    challengeNonce: String,
    pin1: String,
    expectedIdentity: ExpectedCardIdentity
  ) async -> Result<WebEidResponsePayload, WebEidCardFailure> {
    guard Pin1(digits: pin1) != nil else {
      return .failure(.invalidPinEntry)
    }
    guard !Task.isCancelled else {
      return .failure(.cardError)
    }
    let answer: Result<WebEidResponsePayload, WebEidCardFailure>? =
      await CardMaintenance.onReader { operations in
        authenticateInSession(
          operations,
          origin: origin,
          challengeNonce: challengeNonce,
          pinDigits: pin1,
          policy: .pinned(expectedIdentity)
        )
      }
    return answer ?? .failure(.noCard)
  }

  /// Reads the qualified signing certificate and its advertised Web eID
  /// signature algorithms after the holder grants consent.
  internal static func executeGetSigningCertificate(
    expectedIdentity: ExpectedCardIdentity
  ) async -> Result<WebEidResponsePayload, WebEidCardFailure> {
    guard !Task.isCancelled else {
      return .failure(.cardError)
    }
    let answer: Result<WebEidResponsePayload, WebEidCardFailure>? =
      await CardMaintenance.onReader { operations in
        getSigningCertificateInSession(
          operations,
          expectedIdentity: expectedIdentity
        )
      }
    return answer ?? .failure(.noCard)
  }

  /// Verifies PIN 2, signs the pre-computed document digest, and locally
  /// verifies the resulting raw signature before returning it to Safari.
  internal static func executeSign(
    request: WebEidCommand.SignRequest,
    pin2: String,
    expectedChipSerial: ChipSerial
  ) async -> Result<WebEidResponsePayload, WebEidCardFailure> {
    guard Pin2(digits: pin2) != nil else {
      return .failure(.invalidPinEntry)
    }
    guard !Task.isCancelled else {
      return .failure(.cardError)
    }
    let answer: Result<WebEidResponsePayload, WebEidCardFailure>? =
      await CardMaintenance.onReader { operations in
        signInSession(
          operations,
          request: request,
          pinDigits: pin2,
          policy: .pinned(chipSerial: expectedChipSerial)
        )
      }
    return answer ?? .failure(.noCard)
  }

  internal static func authenticateInSession(
    _ operations: CardOperations,
    origin: WebEidOrigin,
    challengeNonce: String,
    pinDigits: String,
    policy: SessionPolicy
  ) -> Result<WebEidResponsePayload, WebEidCardFailure> {
    guard let pin = Pin1(digits: pinDigits) else {
      return .failure(.invalidPinEntry)
    }
    if let expectedIdentity = policy.expectedIdentity {
      guard let serial = try? operations.readChipSerial(), serial == expectedIdentity.chipSerial
      else {
        return .failure(.certificateMismatch)
      }
    }
    guard let resolved = readResolvedCertificate(operations, signing: false) else {
      return .failure(.certificateUnavailable)
    }
    if let expectedIdentity = policy.expectedIdentity,
      resolved.der != expectedIdentity.certificateDER
    {
      return .failure(.certificateMismatch)
    }
    let openedByPin1 = operations.channelPin == .pin1
    if !openedByPin1, let floorFailure = checkRetryFloor(operations, role: .pin1) {
      return .failure(floorFailure)
    }
    let params = WebEidCrypto.authParameters(for: resolved.profile)
    guard
      let digest = WebEidCrypto.authenticationDigest(
        origin: origin,
        challengeNonce: challengeNonce,
        hashFunction: params.hashFunction
      )
    else {
      return .failure(.unsupportedAlgorithm)
    }
    guard policy.shouldContinue() else {
      return .failure(.cardError)
    }
    return performAuthentication(
      operations,
      resolved: resolved,
      digest: digest,
      pin: pin,
      shouldContinue: policy.shouldContinue
    )
  }

  internal static func getSigningCertificateInSession(
    _ operations: CardOperations,
    expectedIdentity: ExpectedCardIdentity?
  ) -> Result<WebEidResponsePayload, WebEidCardFailure> {
    if let expectedIdentity {
      guard let serial = try? operations.readChipSerial(), serial == expectedIdentity.chipSerial
      else {
        return .failure(.certificateMismatch)
      }
    }
    guard let resolved = readResolvedCertificate(operations, signing: true) else {
      return .failure(.certificateUnavailable)
    }
    if let expectedIdentity, resolved.der != expectedIdentity.certificateDER {
      return .failure(.certificateMismatch)
    }
    return .success(
      .getSigningCertificate(
        certificate: resolved.der.base64EncodedString(),
        supportedSignatureAlgorithms: WebEidCrypto.supportedSigningAlgorithms(
          for: resolved.profile
        )
      )
    )
  }

  internal static func signInSession(
    _ operations: CardOperations,
    request: WebEidCommand.SignRequest,
    pinDigits: String,
    policy: SessionPolicy
  ) -> Result<WebEidResponsePayload, WebEidCardFailure> {
    guard let pin = Pin2(digits: pinDigits) else {
      return .failure(.invalidPinEntry)
    }
    if let expectedChipSerial = policy.expectedChipSerial {
      guard let serial = try? operations.readChipSerial(), serial == expectedChipSerial else {
        return .failure(.certificateMismatch)
      }
    }
    guard let resolved = readResolvedCertificate(operations, signing: true) else {
      return .failure(.certificateUnavailable)
    }
    guard resolved.der == request.certificateDER else {
      return .failure(.certificateMismatch)
    }
    let requiresChange: Bool
    do {
      requiresChange = try operations.requiresPin2ChangeBeforeSigning()
    } catch {
      return .failure(.cardError)
    }
    if requiresChange {
      Task { @MainActor in
        CredentialRetryHealth.shared.markPin2RequiresChangeBeforeSigning()
      }
      return .failure(.pin2RequiresChangeBeforeSigning)
    }
    if operations.channelPin != .pin2, let floorFailure = checkRetryFloor(operations, role: .pin2) {
      return .failure(floorFailure)
    }
    guard policy.shouldContinue() else {
      return .failure(.cardError)
    }
    return performQualifiedSign(
      operations,
      resolved: resolved,
      request: request,
      pin: pin,
      shouldContinue: policy.shouldContinue
    )
  }

  private static func performAuthentication(
    _ operations: CardOperations,
    resolved: ResolvedCertificate,
    digest: Data,
    pin: consuming Pin1,
    shouldContinue: () -> Bool
  ) -> Result<WebEidResponsePayload, WebEidCardFailure> {
    let params = WebEidCrypto.authParameters(for: resolved.profile)
    do {
      if operations.channelPin != .pin1 {
        try operations.verifyPin1(pin.consumeForSingleTransmission())
      }
      guard shouldContinue() else {
        return .failure(.cardError)
      }
      let rawSignature = try operations.computeAuthenticationSignature(
        overDigest: digest,
        algorithm: params.cardAlgorithm,
        expectedSignatureLength: resolved.profile.expectedSignatureLength
      )
      guard
        WebEidCrypto.verifyRawSignature(
          rawSignature,
          overDigest: digest,
          hashFunction: params.hashFunction,
          profile: resolved.profile,
          publicKey: resolved.publicKey
        )
      else {
        return .failure(.cardError)
      }
      return .success(
        WebEidCrypto.makeAuthenticationResponse(
          certificateDER: resolved.der,
          jwsAlgorithm: params.jwsAlgorithm,
          rawSignature: rawSignature,
          appVersion: currentAppVersion()
        )
      )
    } catch {
      return .failure(mapCardError(error, operations: operations))
    }
  }

  private static func performQualifiedSign(
    _ operations: CardOperations,
    resolved: ResolvedCertificate,
    request: WebEidCommand.SignRequest,
    pin: consuming Pin2,
    shouldContinue: () -> Bool
  ) -> Result<WebEidResponsePayload, WebEidCardFailure> {
    let supportedHashes = WebEidCrypto.supportedSigningAlgorithms(for: resolved.profile)
      .map(\.hashFunction)
    guard supportedHashes.contains(request.hashFunction.rawValue) else {
      return .failure(.unsupportedAlgorithm)
    }
    let parameters = WebEidCrypto.signingParameters(
      for: resolved.profile,
      hashFunction: request.hashFunction
    )
    let openedByPin2 = operations.channelPin == .pin2
    do {
      if openedByPin2 || (try? operations.resolveCredentialReferences()) == .organization {
        try operations.selectEsignDirectory()
      }
      if !openedByPin2 {
        try operations.verifyPin2(pin.consumeForSingleTransmission())
      }
      guard shouldContinue() else {
        return .failure(.cardError)
      }
      let rawSignature = try operations.computeQualifiedSignature(
        overDigest: request.hash,
        algorithm: parameters.cardAlgorithm,
        expectedSignatureLength: resolved.profile.expectedSignatureLength
      )
      guard
        WebEidCrypto.verifyRawSignature(
          rawSignature,
          overDigest: request.hash,
          hashFunction: request.hashFunction,
          profile: resolved.profile,
          publicKey: resolved.publicKey
        )
      else {
        return .failure(.cardError)
      }
      return .success(
        .sign(
          signature: rawSignature.base64EncodedString(),
          signatureAlgorithm: parameters.wireAlgorithm
        )
      )
    } catch {
      return .failure(mapCardError(error, operations: operations))
    }
  }
}
