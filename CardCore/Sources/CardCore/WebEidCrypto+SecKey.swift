// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Security

/// Native `SecKey` Web eID authentication helpers shared between the iOS
/// Safari Web Extension and unit tests.
extension WebEidCrypto {
  /// Inputs required to verify a `SecKeyCreateSignature` authentication output
  /// and assemble a Web eID v2.x response payload.
  public struct SecKeyAuthenticationResult: @unchecked Sendable {
    /// Verified HTTPS website origin.
    public let origin: WebEidOrigin

    /// Base64 challenge nonce from the relying party.
    public let challengeNonce: String

    /// Authentication leaf certificate DER bytes.
    public let certificateDER: Data

    /// Card key profile resolved from the leaf certificate.
    public let profile: CardKeyProfile

    /// Public key extracted from the leaf certificate for local verification.
    public let publicKey: SecKey

    /// Signature bytes returned by `SecKeyCreateSignature`.
    public let secKeySignature: Data

    /// Application marketing version reported in the Web eID token.
    public let appVersion: String

    /// Creates a verification input bundle for a native `SecKey` signature.
    public init(
      origin: WebEidOrigin,
      challengeNonce: String,
      certificateDER: Data,
      profile: CardKeyProfile,
      publicKey: SecKey,
      secKeySignature: Data,
      appVersion: String
    ) {
      self.origin = origin
      self.challengeNonce = challengeNonce
      self.certificateDER = certificateDER
      self.profile = profile
      self.publicKey = publicKey
      self.secKeySignature = secKeySignature
      self.appVersion = appVersion
    }
  }

  /// Coordinate byte width for ECDSA P-256 and P-384 signatures.
  private static let ecdsaP256CoordinateOctets = 32
  private static let ecdsaP384CoordinateOctets = 48

  /// Returns the `SecKeyAlgorithm` that hashes `H(origin) || H(nonce)` once
  /// with the profile's Web eID hash function before signing on the card.
  public static func secKeyAuthenticationAlgorithm(
    for profile: CardKeyProfile
  ) -> SecKeyAlgorithm {
    switch profile {
    case .ecdsaP384:
      .ecdsaSignatureMessageX962SHA384

    case .ecdsaP256:
      .ecdsaSignatureMessageX962SHA256

    case .rsa2048, .rsa3072:
      .rsaSignatureMessagePKCS1v15SHA256
    }
  }

  /// Converts a `SecKeyCreateSignature` output (X9.62 DER for ECDSA, raw
  /// PKCS#1 v1.5 for RSA) into the raw signature bytes Web eID expects.
  public static func rawSignature(
    fromSecKeySignature signature: Data,
    profile: CardKeyProfile
  ) -> Data? {
    switch profile {
    case .ecdsaP256:
      return EcdsaSignature.rawConcatenation(
        fromDer: signature,
        coordinateOctets: Self.ecdsaP256CoordinateOctets
      )

    case .ecdsaP384:
      return EcdsaSignature.rawConcatenation(
        fromDer: signature,
        coordinateOctets: Self.ecdsaP384CoordinateOctets
      )

    case .rsa2048, .rsa3072:
      guard signature.count == profile.rawSignatureLength else { return nil }
      return signature
    }
  }

  /// Verifies a `SecKeyCreateSignature` authentication signature against
  /// `result.publicKey` and returns the Web eID v2.x response payload
  /// (fail-closed).
  public static func makeVerifiedAuthenticationResponse(
    from result: SecKeyAuthenticationResult
  ) -> WebEidResponsePayload? {
    let params = authParameters(for: result.profile)
    guard
      let digest = authenticationDigest(
        origin: result.origin,
        challengeNonce: result.challengeNonce,
        hashFunction: params.hashFunction
      ),
      let raw = rawSignature(
        fromSecKeySignature: result.secKeySignature,
        profile: result.profile
      ),
      verifyRawSignature(
        raw,
        overDigest: digest,
        hashFunction: params.hashFunction,
        profile: result.profile,
        publicKey: result.publicKey
      )
    else {
      return nil
    }
    return makeAuthenticationResponse(
      certificateDER: result.certificateDER,
      jwsAlgorithm: params.jwsAlgorithm,
      rawSignature: raw,
      appVersion: result.appVersion
    )
  }
}
