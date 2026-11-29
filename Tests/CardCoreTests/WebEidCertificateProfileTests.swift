// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

/// RFC 5280 authentication-leaf KeyUsage, ExtendedKeyUsage, and algorithm
/// parameter edge-case tests.
@Suite("Web eID certificate profile and algorithm edge cases")
internal struct WebEidCertificateProfileTests {
  private static let nonZeroUnusedBitUsage: UInt8 = 0x81
  private static let sevenUnusedBits: UInt8 = 7

  @Test("CertificateFacts accepts anyExtendedKeyUsage and critical clientAuth EKU")
  internal func acceptsAnyEkuAndCriticalClientAuth() throws {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)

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
      profile: WebEidTestCertificateFactory.ExtensionProfile(
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
        keyUsageUnusedBitsOverride: nil,
        extendedKeyUsageOids: [SignOids.clientAuthentication],
        rawExtraExtendedKeyUsageEntries: [],
        includeEmptyExtendedKeyUsage: false,
        criticalExtendedKeyUsage: true,
        duplicateExtendedKeyUsage: false
      )
    )
    let criticalFacts = try #require(CertificateFacts(der: criticalCert))
    #expect(criticalFacts.isAuthenticationLeaf)
    #expect(!criticalFacts.hasMalformedAuthenticationProfile)
  }

  @Test("CertificateFacts rejects missing KeyUsage, empty EKU, and duplicate EKU extensions")
  internal func rejectsMissingKeyUsageAndMalformedEku() throws {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)

    let missingKeyUsage = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: WebEidTestCertificateFactory.ExtensionProfile(
        keyUsageByte: nil,
        keyUsageUnusedBitsOverride: nil,
        extendedKeyUsageOids: [SignOids.clientAuthentication],
        rawExtraExtendedKeyUsageEntries: [],
        includeEmptyExtendedKeyUsage: false,
        criticalExtendedKeyUsage: false,
        duplicateExtendedKeyUsage: false
      )
    )
    let missingFacts = try #require(CertificateFacts(der: missingKeyUsage))
    #expect(!missingFacts.isAuthenticationLeaf)
    #expect(!missingFacts.hasMalformedAuthenticationProfile)

    let emptyEku = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: WebEidTestCertificateFactory.ExtensionProfile(
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
        keyUsageUnusedBitsOverride: nil,
        extendedKeyUsageOids: [],
        rawExtraExtendedKeyUsageEntries: [],
        includeEmptyExtendedKeyUsage: true,
        criticalExtendedKeyUsage: false,
        duplicateExtendedKeyUsage: false
      )
    )
    let emptyFacts = try #require(CertificateFacts(der: emptyEku))
    #expect(!emptyFacts.isAuthenticationLeaf)
    #expect(emptyFacts.hasMalformedAuthenticationProfile)

    let duplicateEku = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: WebEidTestCertificateFactory.ExtensionProfile(
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
        keyUsageUnusedBitsOverride: nil,
        extendedKeyUsageOids: [SignOids.clientAuthentication],
        rawExtraExtendedKeyUsageEntries: [],
        includeEmptyExtendedKeyUsage: false,
        criticalExtendedKeyUsage: false,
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
        profile: WebEidTestCertificateFactory.ExtensionProfile(
          keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
          keyUsageUnusedBitsOverride: nil,
          extendedKeyUsageOids: [SignOids.clientAuthentication],
          rawExtraExtendedKeyUsageEntries: [badOid],
          includeEmptyExtendedKeyUsage: false,
          criticalExtendedKeyUsage: false,
          duplicateExtendedKeyUsage: false
        )
      )
      let facts = try #require(CertificateFacts(der: cert))
      #expect(!facts.isAuthenticationLeaf)
      #expect(facts.hasMalformedAuthenticationProfile)
    }
  }

  @Test("CertificateFacts distinguishes invalid non-zero unused bits from zero-padded KeyUsage")
  internal func handlesKeyUsageBitStringUnusedBits() throws {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)

    // Non-zero trailing unused bits violate DER BIT STRING rules and flag malformed.
    let badUnusedBits = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: WebEidTestCertificateFactory.ExtensionProfile(
        keyUsageByte: Self.nonZeroUnusedBitUsage,
        keyUsageUnusedBitsOverride: Self.sevenUnusedBits,
        extendedKeyUsageOids: [],
        rawExtraExtendedKeyUsageEntries: [],
        includeEmptyExtendedKeyUsage: false,
        criticalExtendedKeyUsage: false,
        duplicateExtendedKeyUsage: false
      )
    )
    let badUnusedFacts = try #require(CertificateFacts(der: badUnusedBits))
    #expect(!badUnusedFacts.isAuthenticationLeaf)
    #expect(badUnusedFacts.hasMalformedAuthenticationProfile)

    // Zero-padded non-canonical BIT STRING (00 80) has zeroed unused bits and
    // stays accepted for real-world eID issuer compatibility.
    let nonCanonicalZeroPad = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      profile: WebEidTestCertificateFactory.ExtensionProfile(
        keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
        keyUsageUnusedBitsOverride: 0,
        extendedKeyUsageOids: [],
        rawExtraExtendedKeyUsageEntries: [],
        includeEmptyExtendedKeyUsage: false,
        criticalExtendedKeyUsage: false,
        duplicateExtendedKeyUsage: false
      )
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
