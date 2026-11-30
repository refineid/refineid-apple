// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Security

/// Native `SecKey` Web eID authentication helpers shared between the iOS
/// Safari Web Extension and unit tests.
extension WebEidCrypto {
  /// Inputs required to verify a `SecKeyCreateSignature` authentication output
  /// and assemble a Web eID v2.x response payload.
  ///
  /// The public key, key profile, and authentication-leaf KeyUsage are derived
  /// directly from `certificateDER` during verification so an unrelated or
  /// non-authentication certificate can never be emitted beside a signature.
  public struct SecKeyAuthenticationResult: Sendable {
    /// Verified HTTPS website origin.
    public let origin: WebEidOrigin

    /// Base64 challenge nonce from the relying party.
    public let challengeNonce: String

    /// Authentication leaf certificate DER bytes.
    public let certificateDER: Data

    /// Signature bytes returned by `SecKeyCreateSignature`.
    public let secKeySignature: Data

    /// Application marketing version reported in the Web eID token.
    public let appVersion: String

    /// Creates a verification input bundle for a native `SecKey` signature.
    public init(
      origin: WebEidOrigin,
      challengeNonce: String,
      certificateDER: Data,
      secKeySignature: Data,
      appVersion: String
    ) {
      self.origin = origin
      self.challengeNonce = challengeNonce
      self.certificateDER = certificateDER
      self.secKeySignature = secKeySignature
      self.appVersion = appVersion
    }
  }

  /// Coordinate byte width for ECDSA P-256 and P-384 signatures.
  private static let ecdsaP256CoordinateOctets = 32
  private static let ecdsaP384CoordinateOctets = 48

  /// Returns the `SecKeyAlgorithm` derived from `parameters` so outer hashing
  /// and signature padding stay locked to ``authParameters(for:)``, or `nil`
  /// if `parameters.cardAlgorithm.hash` disagrees with `parameters.hashFunction`.
  public static func secKeyAuthenticationAlgorithm(
    for parameters: AuthParameters
  ) -> SecKeyAlgorithm? {
    guard parameters.cardAlgorithm.hash == parameters.hashFunction.signingHash else {
      return nil
    }
    switch parameters.cardAlgorithm.scheme {
    case .ecdsa:
      return Self.ecdsaMessageAlgorithm(for: parameters.hashFunction)

    case .rsaPkcs1:
      return Self.rsaPkcs1MessageAlgorithm(for: parameters.hashFunction)

    case .rsaPss:
      return Self.rsaPssMessageAlgorithm(for: parameters.hashFunction)
    }
  }

  private static func ecdsaMessageAlgorithm(for hash: WebEidHashFunction) -> SecKeyAlgorithm {
    switch hash {
    case .sha224:
      .ecdsaSignatureMessageX962SHA224

    case .sha256:
      .ecdsaSignatureMessageX962SHA256

    case .sha384:
      .ecdsaSignatureMessageX962SHA384

    case .sha512:
      .ecdsaSignatureMessageX962SHA512
    }
  }

  private static func rsaPkcs1MessageAlgorithm(for hash: WebEidHashFunction) -> SecKeyAlgorithm {
    switch hash {
    case .sha224:
      .rsaSignatureMessagePKCS1v15SHA224

    case .sha256:
      .rsaSignatureMessagePKCS1v15SHA256

    case .sha384:
      .rsaSignatureMessagePKCS1v15SHA384

    case .sha512:
      .rsaSignatureMessagePKCS1v15SHA512
    }
  }

  private static func rsaPssMessageAlgorithm(for hash: WebEidHashFunction) -> SecKeyAlgorithm {
    switch hash {
    case .sha224:
      .rsaSignatureMessagePSSSHA224

    case .sha256:
      .rsaSignatureMessagePSSSHA256

    case .sha384:
      .rsaSignatureMessagePSSSHA384

    case .sha512:
      .rsaSignatureMessagePSSSHA512
    }
  }

  /// Returns the `SecKeyAlgorithm` matching ``authParameters(for:)`` for `profile`.
  public static func secKeyAuthenticationAlgorithm(
    for profile: CardKeyProfile
  ) -> SecKeyAlgorithm? {
    secKeyAuthenticationAlgorithm(for: authParameters(for: profile))
  }

  /// Converts a `SecKeyCreateSignature` output (X9.62 DER for ECDSA, raw
  /// PKCS#1 v1.5 or PSS octets for RSA) into the raw signature bytes Web eID expects.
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

  /// Parses `result.certificateDER`, verifies that it is an authentication leaf
  /// certificate, verifies `result.secKeySignature` against the certificate's
  /// own public key, and returns the Web eID v2.x response payload (fail-closed).
  public static func makeVerifiedAuthenticationResponse(
    from result: SecKeyAuthenticationResult
  ) -> WebEidResponsePayload? {
    guard
      let facts = CertificateFacts(der: result.certificateDER),
      facts.isAuthenticationLeaf,
      let certificate = SecCertificateCreateWithData(nil, result.certificateDER as CFData),
      let publicKey = SecCertificateCopyKey(certificate),
      let profile = CardKeyProfile.resolve(fromPublicKey: publicKey)
    else {
      return nil
    }
    let params = authParameters(for: profile)
    guard
      let digest = authenticationDigest(
        origin: result.origin,
        challengeNonce: result.challengeNonce,
        hashFunction: params.hashFunction
      ),
      let raw = rawSignature(
        fromSecKeySignature: result.secKeySignature,
        profile: profile
      ),
      verifyRawSignature(
        raw,
        overDigest: digest,
        hashFunction: params.hashFunction,
        profile: profile,
        publicKey: publicKey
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
