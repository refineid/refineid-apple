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
  private static let sixUnusedBits: UInt8 = 6
  private static let undefinedBitNineMask: UInt8 = 0x40
  private static let decipherOnlyByte: UInt8 = 0x80

  private static func makeProfile(
    isCA: Bool = false,
    keyUsageByte: UInt8? = WebEidTestCertificateFactory.digitalSignatureUsage,
    rawKeyUsageBitStringOverride: Data? = nil,
    extendedKeyUsageOids: [String] = [],
    rawExtraExtendedKeyUsageEntries: [Data] = [],
    includeEmptyExtendedKeyUsage: Bool = false,
    criticalExtendedKeyUsage: Bool = false,
    duplicateExtendedKeyUsage: Bool = false
  ) -> WebEidTestCertificateFactory.ExtensionProfile {
    WebEidTestCertificateFactory.ExtensionProfile(
      isCA: isCA,
      keyUsageByte: keyUsageByte,
      rawKeyUsageBitStringOverride: rawKeyUsageBitStringOverride,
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

  @Test("CertificateFacts enforces DER NamedBitList minimality and 9-bit KeyUsage range")
  internal func enforcesCanonicalDerKeyUsageMinimalityAndBitRange() throws {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)

    // Canonical two-octet digitalSignature + keyAgreement + decipherOnly is valid per RFC 5280.
    let decipherOnly = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: Self.makeProfile(
        rawKeyUsageBitStringOverride: Data([
          Self.sevenUnusedBits,
          WebEidTestCertificateFactory.digitalSignatureAndKeyAgreementUsage,
          Self.decipherOnlyByte,
        ])
      )
    )
    let decipherOnlyFacts = try #require(CertificateFacts(der: decipherOnly))
    #expect(decipherOnlyFacts.isAuthenticationLeaf)
    #expect(!decipherOnlyFacts.hasMalformedAuthenticationProfile)

    let malformedBitStrings = [
      // All-zero KeyUsage violates RFC 5280 §4.2.1.3.
      Data([0, WebEidTestCertificateFactory.allZeroKeyUsage]),
      // Non-zero trailing unused bits violate DER BIT STRING encoding.
      Data([Self.sevenUnusedBits, Self.nonZeroUnusedBitUsage]),
      // Redundant trailing zero bits violate DER NamedBitList minimality.
      Data([0, WebEidTestCertificateFactory.digitalSignatureUsage]),
      // Extra trailing zero octet violates DER NamedBitList minimality.
      Data([0, WebEidTestCertificateFactory.digitalSignatureUsage, 0]),
      // decipherOnly without keyAgreement is undefined under RFC 5280 §4.2.1.3.
      Data([
        Self.sevenUnusedBits,
        WebEidTestCertificateFactory.digitalSignatureUsage,
        Self.decipherOnlyByte,
      ]),
      // Undefined bit 9 exceeds RFC 5280's 9-bit KeyUsage definition.
      Data([
        Self.sixUnusedBits,
        WebEidTestCertificateFactory.digitalSignatureUsage,
        Self.undefinedBitNineMask,
      ]),
    ]
    for rawBits in malformedBitStrings {
      let cert = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
        privateKey: key,
        kind: .ecP256,
        profile: Self.makeProfile(rawKeyUsageBitStringOverride: rawBits)
      )
      let facts = try #require(CertificateFacts(der: cert))
      #expect(!facts.isAuthenticationLeaf)
      #expect(facts.hasMalformedAuthenticationProfile)
    }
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
