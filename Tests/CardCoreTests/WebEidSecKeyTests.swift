// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation
import Security
import Testing

@testable import CardCore

/// End-to-end native `SecKeyCreateSignature` verification tests for Web eID
/// authentication across ECDSA P-384, ECDSA P-256, and RSA-2048/3072 profiles.
@Suite("Web eID native SecKey authentication cryptography")
internal struct WebEidSecKeyTests {
  private struct ProfileCase {
    let kind: WebEidTestCertificateFactory.KeyKind
    let profile: CardKeyProfile
    let expectedJws: String
  }

  private enum TestingError: Error {
    case unexpectedPayload
  }

  private static let sampleChallengeNonce = "1234567890abcdef1234567890abcdef1234567890abcdef"
  private static let otherChallengeNonce = "fedcba0987654321fedcba0987654321fedcba0987654321"
  private static let sampleAppVersion = "26.11.29"

  private static func signPayload(
    _ payload: Data,
    with privateKey: SecKey,
    algorithm: SecKeyAlgorithm
  ) throws -> Data {
    var cfError: Unmanaged<CFError>?
    return try #require(
      SecKeyCreateSignature(privateKey, algorithm, payload as CFData, &cfError) as Data?
    )
  }

  private static func verifyResponse(
    origin: WebEidOrigin,
    certificateDER: Data,
    signature: Data,
    nonce: String = sampleChallengeNonce
  ) -> WebEidResponsePayload? {
    WebEidCrypto.makeVerifiedAuthenticationResponse(
      from: WebEidCrypto.SecKeyAuthenticationResult(
        origin: origin,
        challengeNonce: nonce,
        certificateDER: certificateDER,
        secKeySignature: signature,
        appVersion: Self.sampleAppVersion
      )
    )
  }

  private static func verifiedAuthToken(
    origin: WebEidOrigin,
    certificateDER: Data,
    signature: Data
  ) throws -> WebEidResponsePayload.AuthenticationToken {
    let payload = try #require(
      Self.verifyResponse(origin: origin, certificateDER: certificateDER, signature: signature)
    )
    guard case .authenticate(let token) = payload else {
      throw TestingError.unexpectedPayload
    }
    return token
  }

  private static func makeRejectedUsageCertificates(
    authKey: SecKey,
    otherKey: SecKey
  ) throws -> [Data] {
    [
      Data([0x30, 0x00]),
      try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: otherKey, kind: .ecP256,
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage
      ),
      try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: authKey, kind: .ecP256,
        keyUsageByte: WebEidTestCertificateFactory.nonRepudiationUsage
      ),
      try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: authKey, kind: .ecP256,
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureAndNonRepudiationUsage
      ),
      try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: authKey, kind: .ecP256,
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureAndKeyCertSignUsage
      ),
      try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: authKey, kind: .ecP256,
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
        extendedKeyUsageOids: [SignOids.timestampingKeyPurpose]
      ),
    ]
  }

  @Test("P-384 SecKey signature matches independent SHA-384 Web eID vector")
  internal func p384SecKeySignatureMatchesIndependentVector() throws {
    let privateKey = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP384)
    let certDER = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: privateKey,
      kind: .ecP384,
      keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
      extendedKeyUsageOids: [SignOids.clientAuthentication]
    )
    let originString = "https://tara.ria.ee"
    let origin = try #require(WebEidOrigin(originString))
    let independentPayload =
      Data(SHA384.hash(data: Data(originString.utf8)))
      + Data(SHA384.hash(data: Data(Self.sampleChallengeNonce.utf8)))
    let params = WebEidCrypto.authParameters(for: .ecdsaP384)
    #expect(
      WebEidCrypto.authenticationSignedPayload(
        origin: origin,
        challengeNonce: Self.sampleChallengeNonce,
        hashFunction: params.hashFunction
      ) == independentPayload
    )
    let algorithm = try #require(WebEidCrypto.secKeyAuthenticationAlgorithm(for: params))
    let derSig = try Self.signPayload(independentPayload, with: privateKey, algorithm: algorithm)
    let token = try Self.verifiedAuthToken(
      origin: origin, certificateDER: certDER, signature: derSig
    )
    #expect(token.algorithm == WebEidValues.jwsEs384)
    #expect(token.unverifiedCertificate == certDER.base64EncodedString())
    let rawSig = try #require(Data(base64Encoded: token.signature))
    #expect(rawSig.count == CardKeyProfile.ecdsaP384.rawSignatureLength)
    let cert = try #require(SecCertificateCreateWithData(nil, certDER as CFData))
    let publicKey = try #require(SecCertificateCopyKey(cert))
    let reEncodedDer = try #require(EcdsaSignature.derFromRawConcatenation(rawSig))
    #expect(
      SecKeyVerifySignature(
        publicKey, .ecdsaSignatureMessageX962SHA384,
        independentPayload as CFData, reEncodedDer as CFData, nil
      )
    )
  }

  @Test("Tampered SecKey signature fails closed")
  internal func tamperedSecKeySignatureFailsClosed() throws {
    let privateKey = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP384)
    let certDER = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: privateKey, kind: .ecP384,
      keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage
    )
    let origin = try #require(WebEidOrigin("https://tara.ria.ee"))
    let signedPayload = try #require(
      WebEidCrypto.authenticationSignedPayload(
        origin: origin, challengeNonce: Self.sampleChallengeNonce, hashFunction: .sha384
      )
    )
    let algorithm = try #require(WebEidCrypto.secKeyAuthenticationAlgorithm(for: .ecdsaP384))
    let validSig = try Self.signPayload(signedPayload, with: privateKey, algorithm: algorithm)
    var tampered = validSig
    tampered[tampered.count - 1] ^= 0x01
    #expect(
      Self.verifyResponse(origin: origin, certificateDER: certDER, signature: tampered) == nil
    )
    #expect(
      Self.verifyResponse(
        origin: origin, certificateDER: certDER, signature: validSig + Data([0x00])
      ) == nil
    )
  }

  @Test("P-256, RSA-2048, and RSA-3072 SecKey signatures produce verified Web eID tokens")
  internal func p256AndRsaSecKeySignaturesVerifyEndToEnd() throws {
    let originString = "https://web-eid.eu"
    let origin = try #require(WebEidOrigin(originString))
    let sha256Payload =
      Data(SHA256.hash(data: Data(originString.utf8)))
      + Data(SHA256.hash(data: Data(Self.sampleChallengeNonce.utf8)))

    let cases = [
      ProfileCase(kind: .ecP256, profile: .ecdsaP256, expectedJws: WebEidValues.jwsEs256),
      ProfileCase(kind: .rsa2048, profile: .rsa2048, expectedJws: WebEidValues.jwsRs256),
      ProfileCase(kind: .rsa3072, profile: .rsa3072, expectedJws: WebEidValues.jwsRs256),
    ]
    for item in cases {
      let privateKey = try WebEidTestCertificateFactory.makeEphemeralKey(item.kind)
      let certDER = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: privateKey, kind: item.kind,
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage
      )
      let algorithm = try #require(WebEidCrypto.secKeyAuthenticationAlgorithm(for: item.profile))
      let secSig = try Self.signPayload(sha256Payload, with: privateKey, algorithm: algorithm)
      let token = try Self.verifiedAuthToken(
        origin: origin, certificateDER: certDER, signature: secSig
      )
      #expect(token.algorithm == item.expectedJws)
      let rawSig = try #require(Data(base64Encoded: token.signature))
      #expect(rawSig.count == item.profile.rawSignatureLength)
    }
  }

  @Test("Verification rejects malformed, mismatched, QES, CA, and non-clientAuth EKU certs")
  internal func verificationRejectsNonAuthenticationCertificates() throws {
    let origin = try #require(WebEidOrigin("https://tara.ria.ee"))
    let payload = try #require(
      WebEidCrypto.authenticationSignedPayload(
        origin: origin, challengeNonce: Self.sampleChallengeNonce, hashFunction: .sha256
      )
    )
    let authKey = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)
    let otherKey = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)
    let algorithm = try #require(WebEidCrypto.secKeyAuthenticationAlgorithm(for: .ecdsaP256))
    let authSig = try Self.signPayload(payload, with: authKey, algorithm: algorithm)
    for badCert in try Self.makeRejectedUsageCertificates(authKey: authKey, otherKey: otherKey) {
      #expect(
        Self.verifyResponse(origin: origin, certificateDER: badCert, signature: authSig) == nil
      )
    }
  }

  @Test("Verification rejects wrong origin, wrong challenge nonce, and mismatched hash")
  internal func verificationRejectsWrongOriginNonceAndHashAlgorithm() throws {
    let privateKey = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP384)
    let certDER = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: privateKey, kind: .ecP384,
      keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage
    )
    let origin = try #require(WebEidOrigin("https://tara.ria.ee"))
    let otherOrigin = try #require(WebEidOrigin("https://evil.example"))
    let sha384Payload = try #require(
      WebEidCrypto.authenticationSignedPayload(
        origin: origin, challengeNonce: Self.sampleChallengeNonce, hashFunction: .sha384
      )
    )
    let sha384Algorithm = try #require(WebEidCrypto.secKeyAuthenticationAlgorithm(for: .ecdsaP384))
    let validSig = try Self.signPayload(sha384Payload, with: privateKey, algorithm: sha384Algorithm)
    #expect(
      Self.verifyResponse(origin: otherOrigin, certificateDER: certDER, signature: validSig) == nil
    )
    #expect(
      Self.verifyResponse(
        origin: origin, certificateDER: certDER, signature: validSig,
        nonce: Self.otherChallengeNonce
      ) == nil
    )

    let sha256Payload = try #require(
      WebEidCrypto.authenticationSignedPayload(
        origin: origin, challengeNonce: Self.sampleChallengeNonce, hashFunction: .sha256
      )
    )
    let wrongHashSig = try Self.signPayload(
      sha256Payload, with: privateKey, algorithm: .ecdsaSignatureMessageX962SHA256
    )
    #expect(
      Self.verifyResponse(origin: origin, certificateDER: certDER, signature: wrongHashSig) == nil
    )
  }
}
