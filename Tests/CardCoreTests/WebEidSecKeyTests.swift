// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoTokenKit
import Foundation
import Security
import Testing

@testable import CardCore

@Suite("Web eID native SecKey authentication helpers")
internal struct WebEidSecKeyTests {
  private static let p384KeySizeBits = 384
  private static let p256KeySizeBits = 256
  private static let sampleChallengeNonce = "1234567890abcdef1234567890abcdef1234567890abcdef"
  private static let sampleAppVersion = "26.11.29"

  private static func makeEphemeralEcKey(bits: Int) throws -> SecKey {
    let attributes: [String: Any] = [
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits as String: bits,
    ]
    var cfError: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &cfError) else {
      throw try #require(cfError?.takeRetainedValue())
    }
    return key
  }

  @Test("SecKey ECDSA P-384 signature verifies and encodes as raw 96-byte Web eID token")
  internal func p384SecKeySignatureProducesVerifiedWebEidToken() throws {
    let privateKey = try Self.makeEphemeralEcKey(bits: Self.p384KeySizeBits)
    let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
    let origin = try #require(WebEidOrigin(rawValue: "https://tara.ria.ee"))
    let params = WebEidCrypto.authParameters(for: .ecdsaP384)
    let signedPayload = try #require(
      WebEidCrypto.authenticationSignedPayload(
        origin: origin,
        challengeNonce: Self.sampleChallengeNonce,
        hashFunction: params.hashFunction
      )
    )
    let algorithm = WebEidCrypto.secKeyAuthenticationAlgorithm(for: .ecdsaP384)
    var cfError: Unmanaged<CFError>?
    let derSignature = try #require(
      SecKeyCreateSignature(privateKey, algorithm, signedPayload as CFData, &cfError) as Data?
    )
    let certDER = Data([0x30, 0x82, 0x01, 0x00])
    let authResult = WebEidCrypto.SecKeyAuthenticationResult(
      origin: origin,
      challengeNonce: Self.sampleChallengeNonce,
      certificateDER: certDER,
      profile: .ecdsaP384,
      publicKey: publicKey,
      secKeySignature: derSignature,
      appVersion: Self.sampleAppVersion
    )
    let payload = try #require(
      WebEidCrypto.makeVerifiedAuthenticationResponse(from: authResult)
    )
    guard case .authenticate(let token) = payload else {
      Issue.record("Expected authenticate response payload")
      return
    }
    #expect(token.algorithm == WebEidValues.jwsEs384)
    #expect(token.unverifiedCertificate == certDER.base64EncodedString())
    let rawSig = try #require(Data(base64Encoded: token.signature))
    #expect(rawSig.count == CardKeyProfile.ecdsaP384.rawSignatureLength)
    #expect(token.appVersion == WebEidValues.appVersionPrefix + Self.sampleAppVersion)

    // Tampered signature must fail closed.
    var tampered = derSignature
    tampered[tampered.count - 1] ^= 0x01
    let tamperedResult = WebEidCrypto.SecKeyAuthenticationResult(
      origin: origin,
      challengeNonce: Self.sampleChallengeNonce,
      certificateDER: certDER,
      profile: .ecdsaP384,
      publicKey: publicKey,
      secKeySignature: tampered,
      appVersion: Self.sampleAppVersion
    )
    #expect(WebEidCrypto.makeVerifiedAuthenticationResponse(from: tamperedResult) == nil)
  }

  @Test("SecKey ECDSA P-256 signature produces verified 64-byte Web eID token")
  internal func p256SecKeySignatureProducesVerifiedWebEidToken() throws {
    let privateKey = try Self.makeEphemeralEcKey(bits: Self.p256KeySizeBits)
    let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
    let origin = try #require(WebEidOrigin(rawValue: "https://web-eid.eu"))
    let params = WebEidCrypto.authParameters(for: .ecdsaP256)
    let signedPayload = try #require(
      WebEidCrypto.authenticationSignedPayload(
        origin: origin,
        challengeNonce: Self.sampleChallengeNonce,
        hashFunction: params.hashFunction
      )
    )
    let algorithm = WebEidCrypto.secKeyAuthenticationAlgorithm(for: .ecdsaP256)
    var cfError: Unmanaged<CFError>?
    let derSignature = try #require(
      SecKeyCreateSignature(privateKey, algorithm, signedPayload as CFData, &cfError) as Data?
    )
    let authResult = WebEidCrypto.SecKeyAuthenticationResult(
      origin: origin,
      challengeNonce: Self.sampleChallengeNonce,
      certificateDER: Data([0x30, 0x00]),
      profile: .ecdsaP256,
      publicKey: publicKey,
      secKeySignature: derSignature,
      appVersion: Self.sampleAppVersion
    )
    let payload = try #require(
      WebEidCrypto.makeVerifiedAuthenticationResponse(from: authResult)
    )
    guard case .authenticate(let token) = payload else {
      Issue.record("Expected authenticate response payload")
      return
    }
    #expect(token.algorithm == WebEidValues.jwsEs256)
    let rawSig = try #require(Data(base64Encoded: token.signature))
    #expect(rawSig.count == CardKeyProfile.ecdsaP256.rawSignatureLength)
  }

  @Test("Token selector filters non-RefineID tokens and disambiguates active physical readers")
  internal func tokenSelectorRules() {
    let ownLocal = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + "refineid-card-aa0000001",
      hasPhysicalReaderSlot: false,
      isSupportedProfile: true
    )
    let ownReader = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + "refineid-card-bb0000002",
      hasPhysicalReaderSlot: true,
      isSupportedProfile: true
    )
    let ownRapp = WebEidTokenSelector.Candidate(
      tokenID: PersistentTokenIdentity.tokenPrefix + "remote-1",
      hasPhysicalReaderSlot: false,
      isSupportedProfile: true
    )
    let credentialEntry = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + DriverConfiguredCredentials.configurationInstanceID,
      hasPhysicalReaderSlot: false,
      isSupportedProfile: true
    )
    let displacedRemote = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + PersistentTokenIdentity.instancePrefix + "old",
      hasPhysicalReaderSlot: false,
      isSupportedProfile: true
    )
    let foreign = WebEidTokenSelector.Candidate(
      tokenID: "com.apple.secelemtoken:1",
      hasPhysicalReaderSlot: true,
      isSupportedProfile: true
    )

    #expect(WebEidTokenSelector.select(from: []) == .fallbackToApp)
    #expect(
      WebEidTokenSelector.select(from: [foreign, credentialEntry, displacedRemote])
        == .fallbackToApp
    )
    #expect(WebEidTokenSelector.select(from: [foreign, ownLocal]) == .selected(index: 1))
    #expect(WebEidTokenSelector.select(from: [ownRapp]) == .selected(index: 0))
    #expect(WebEidTokenSelector.select(from: [ownLocal, ownReader]) == .selected(index: 1))
    #expect(WebEidTokenSelector.select(from: [ownLocal, ownRapp]) == .fallbackToApp)
  }

  @Test("Error disposition maps cancellation, fallback, and fatal codes accurately")
  internal func errorDispositionClassification() {
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: NSOSStatusErrorDomain,
        code: Int(errSecUserCanceled)
      ) == .userCancelled
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: NSOSStatusErrorDomain,
        code: Int(errSecAuthFailed)
      ) == .userCancelled
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: TKError.errorDomain,
        code: TKError.Code.canceledByUser.rawValue
      ) == .userCancelled
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: TKError.errorDomain,
        code: TKError.Code.authenticationFailed.rawValue
      ) == .userCancelled
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: TKError.errorDomain,
        code: TKError.Code.tokenNotFound.rawValue
      ) == .fallbackToApp
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: TKError.errorDomain,
        code: TKError.Code.objectNotFound.rawValue
      ) == .fallbackToApp
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: NSOSStatusErrorDomain,
        code: Int(errSecItemNotFound)
      ) == .fallbackToApp
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: TKError.errorDomain,
        code: TKError.Code.corruptedData.rawValue
      ) == .nativeFatal
    )
  }
}
