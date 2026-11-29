// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

/// RFC 5280 authentication-leaf KeyUsage, ExtendedKeyUsage, BasicConstraints,
/// and algorithm parameter edge-case tests.
@Suite("Web eID certificate profile and algorithm edge cases")
internal struct WebEidCertificateProfileTests {
  private static let nonZeroUnusedBitUsage: UInt8 = 0x81
  private static let sevenUnusedBits: UInt8 = 7

  private static func makeProfile(
    isCA: Bool = false,
    keyUsageByte: UInt8? = WebEidTestCertificateFactory.digitalSignatureUsage,
    keyUsageUnusedBitsOverride: UInt8? = nil,
    extendedKeyUsageOids: [String] = [],
    rawExtraExtendedKeyUsageEntries: [Data] = [],
    includeEmptyExtendedKeyUsage: Bool = false,
    criticalExtendedKeyUsage: Bool = false,
    duplicateExtendedKeyUsage: Bool = false
  ) -> WebEidTestCertificateFactory.ExtensionProfile {
    WebEidTestCertificateFactory.ExtensionProfile(
      isCA: isCA,
      keyUsageByte: keyUsageByte,
      keyUsageUnusedBitsOverride: keyUsageUnusedBitsOverride,
      extendedKeyUsageOids: extendedKeyUsageOids,
      rawExtraExtendedKeyUsageEntries: rawExtraExtendedKeyUsageEntries,
      includeEmptyExtendedKeyUsage: includeEmptyExtendedKeyUsage,
      criticalExtendedKeyUsage: criticalExtendedKeyUsage,
      duplicateExtendedKeyUsage: duplicateExtendedKeyUsage
    )
  }

  @Test("CertificateFacts accepts real-card KeyUsage combinations, anyEKU, and critical clientAuth")
  internal func acceptsRealCardKeyUsagesAnyEkuAndCriticalClientAuth() throws {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)

    for usage in [
      WebEidTestCertificateFactory.digitalSignatureUsage,
      WebEidTestCertificateFactory.digitalSignatureAndKeyEnciphermentUsage,
      WebEidTestCertificateFactory.digitalSignatureAndKeyAgreementUsage,
    ] {
      let cert = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: key,
        kind: .ecP256,
        keyUsageByte: usage,
        extendedKeyUsageOids: [SignOids.clientAuthentication]
      )
      let facts = try #require(CertificateFacts(der: cert))
      #expect(facts.isAuthenticationLeaf)
      #expect(!facts.hasMalformedAuthenticationProfile)
    }

    let anyEkuCert = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
      extendedKeyUsageOids: [SignOids.anyExtendedKeyUsage]
    )
    let anyEkuFacts = try #require(CertificateFacts(der: anyEkuCert))
    #expect(anyEkuFacts.isAuthenticationLeaf)
    #expect(!anyEkuFacts.hasMalformedAuthenticationProfile)

    let criticalCert = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(
        extendedKeyUsageOids: [SignOids.clientAuthentication],
        criticalExtendedKeyUsage: true
      )
    )
    let criticalFacts = try #require(CertificateFacts(der: criticalCert))
    #expect(criticalFacts.isAuthenticationLeaf)
    #expect(!criticalFacts.hasMalformedAuthenticationProfile)
  }

  @Test("CertificateFacts rejects missing KeyUsage, BasicConstraints cA=TRUE, empty/duplicate EKU")
  internal func rejectsMissingKeyUsageCaAndMalformedEku() throws {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)

    let missingKeyUsage = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(
        keyUsageByte: nil,
        extendedKeyUsageOids: [SignOids.clientAuthentication]
      )
    )
    let missingFacts = try #require(CertificateFacts(der: missingKeyUsage))
    #expect(!missingFacts.isAuthenticationLeaf)
    #expect(!missingFacts.hasMalformedAuthenticationProfile)

    let caCert = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(
        isCA: true,
        extendedKeyUsageOids: [SignOids.clientAuthentication]
      )
    )
    let caFacts = try #require(CertificateFacts(der: caCert))
    #expect(!caFacts.isAuthenticationLeaf)
    #expect(!caFacts.hasMalformedAuthenticationProfile)

    let emptyEku = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(includeEmptyExtendedKeyUsage: true)
    )
    let emptyFacts = try #require(CertificateFacts(der: emptyEku))
    #expect(!emptyFacts.isAuthenticationLeaf)
    #expect(emptyFacts.hasMalformedAuthenticationProfile)

    let duplicateEku = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(
        extendedKeyUsageOids: [SignOids.clientAuthentication],
        duplicateExtendedKeyUsage: true
      )
    )
    let duplicateFacts = try #require(CertificateFacts(der: duplicateEku))
    #expect(!duplicateFacts.isAuthenticationLeaf)
    #expect(duplicateFacts.hasMalformedAuthenticationProfile)
  }

  @Test("CertificateFacts flags malformed sibling EKU OIDs even alongside valid clientAuth")
  internal func rejectsMalformedSiblingEkuPurposeOids() throws {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)
    let malformedOids = [
      DerEncoder.tlv(DerValues.tagObjectIdentifier, Data()),
      DerEncoder.tlv(DerValues.tagObjectIdentifier, Data([0x2A, 0x86])),
      DerEncoder.tlv(DerValues.tagObjectIdentifier, Data([0x80, 0x01])),
    ]
    for badOid in malformedOids {
      let cert = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: key,
        kind: .ecP256,
        profile: Self.makeProfile(
          extendedKeyUsageOids: [SignOids.clientAuthentication],
          rawExtraExtendedKeyUsageEntries: [badOid]
        )
      )
      let facts = try #require(CertificateFacts(der: cert))
      #expect(!facts.isAuthenticationLeaf)
      #expect(facts.hasMalformedAuthenticationProfile)
    }
  }

  @Test("CertificateFacts rejects all-zero and non-zero unused KeyUsage bits, allows zero-padding")
  internal func handlesKeyUsageBitStringUnusedBitsAndAllZero() throws {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)

    // RFC 5280 section 4.2.1.3 requires at least one KeyUsage bit to be asserted.
    let allZero = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(
        keyUsageByte: WebEidTestCertificateFactory.allZeroKeyUsage,
        keyUsageUnusedBitsOverride: 0
      )
    )
    let allZeroFacts = try #require(CertificateFacts(der: allZero))
    #expect(!allZeroFacts.isAuthenticationLeaf)
    #expect(allZeroFacts.hasMalformedAuthenticationProfile)

    let badUnusedBits = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(
        keyUsageByte: Self.nonZeroUnusedBitUsage,
        keyUsageUnusedBitsOverride: Self.sevenUnusedBits
      )
    )
    let badUnusedFacts = try #require(CertificateFacts(der: badUnusedBits))
    #expect(!badUnusedFacts.isAuthenticationLeaf)
    #expect(badUnusedFacts.hasMalformedAuthenticationProfile)

    let nonCanonicalZeroPad = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(keyUsageUnusedBitsOverride: 0)
    )
    let nonCanonicalFacts = try #require(CertificateFacts(der: nonCanonicalZeroPad))
    #expect(nonCanonicalFacts.isAuthenticationLeaf)
    #expect(!nonCanonicalFacts.hasMalformedAuthenticationProfile)
  }

  @Test("secKeyAuthenticationAlgorithm returns nil when card algorithm and hash function disagree")
  internal func secKeyAuthenticationAlgorithmFailsClosedOnMismatch() {
    let mismatched = WebEidCrypto.AuthParameters(
      jwsAlgorithm: WebEidValues.jwsEs384,
      hashFunction: .sha384,
      cardAlgorithm: SigningAlgorithm(hash: .sha256, scheme: .ecdsa)
    )
    #expect(WebEidCrypto.secKeyAuthenticationAlgorithm(for: mismatched) == nil)
  }
}
