// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Security
import Testing

@testable import CardCore

/// Ephemeral key and self-signed X.509 v3 certificate generator for Web eID
/// `SecKey` verification tests across ECDSA P-256/P-384 and RSA-2048/3072.
internal enum WebEidTestCertificateFactory {
  internal enum KeyKind {
    case ecP256
    case ecP384
    case rsa2048
    case rsa3072
  }

  /// Extension options for testing canonical and edge-case X.509 certificate profiles.
  internal struct ExtensionProfile {
    internal let isCA: Bool
    internal let keyUsageByte: UInt8?
    internal let rawKeyUsageBitStringOverride: Data?
    internal let extendedKeyUsageOids: [String]
    internal let rawExtraExtendedKeyUsageEntries: [Data]
    internal let includeEmptyExtendedKeyUsage: Bool
    internal let criticalExtendedKeyUsage: Bool
    internal let duplicateExtendedKeyUsage: Bool

    internal static func standard(
      keyUsageByte: UInt8,
      extendedKeyUsageOids: [String]
    ) -> Self {
      Self(
        isCA: false,
        keyUsageByte: keyUsageByte,
        rawKeyUsageBitStringOverride: nil,
        extendedKeyUsageOids: extendedKeyUsageOids,
        rawExtraExtendedKeyUsageEntries: [],
        includeEmptyExtendedKeyUsage: false,
        criticalExtendedKeyUsage: false,
        duplicateExtendedKeyUsage: false
      )
    }
  }

  private struct AlgorithmDescriptors {
    let spkiAlg: Data
    let sigAlg: Data
    let secSigAlg: SecKeyAlgorithm
  }

  private static let p256Bits = 256
  private static let p384Bits = 384
  private static let rsa2048Bits = 2_048
  private static let rsa3072Bits = 3_072
  private static let x509V3Version = 2
  private static let ecPublicKeyOid = "1.2.840.10045.2.1"
  private static let secp256r1Oid = "1.2.840.10045.3.1.7"
  private static let secp384r1Oid = "1.3.132.0.34"
  private static let rsaEncryptionOid = "1.2.840.113549.1.1.1"
  private static let ecdsaSha256Oid = "1.2.840.10045.4.3.2"
  private static let ecdsaSha384Oid = "1.2.840.10045.4.3.3"
  private static let rsaSha256Oid = "1.2.840.113549.1.1.11"
  private static let commonNameOid = "2.5.4.3"
  private static let basicConstraintsOid = "2.5.29.19"
  private static let keyUsageOid = "2.5.29.15"

  internal static let digitalSignatureUsage: UInt8 = 0x80
  internal static let nonRepudiationUsage: UInt8 = 0x40
  internal static let digitalSignatureAndKeyEnciphermentUsage: UInt8 = 0xA0
  internal static let digitalSignatureAndKeyAgreementUsage: UInt8 = 0x88
  internal static let digitalSignatureAndNonRepudiationUsage: UInt8 = 0xC0
  internal static let digitalSignatureAndKeyCertSignUsage: UInt8 = 0x84
  internal static let allZeroKeyUsage: UInt8 = 0x00

  internal static func makeEphemeralKey(_ kind: KeyKind) throws -> SecKey {
    let keyType: CFString
    let bits: Int
    switch kind {
    case .ecP256:
      keyType = kSecAttrKeyTypeECSECPrimeRandom
      bits = Self.p256Bits
    case .ecP384:
      keyType = kSecAttrKeyTypeECSECPrimeRandom
      bits = Self.p384Bits
    case .rsa2048:
      keyType = kSecAttrKeyTypeRSA
      bits = Self.rsa2048Bits
    case .rsa3072:
      keyType = kSecAttrKeyTypeRSA
      bits = Self.rsa3072Bits
    }
    let attributes: [String: Any] = [
      kSecAttrKeyType as String: keyType,
      kSecAttrKeySizeInBits as String: bits,
    ]
    var cfError: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &cfError) else {
      throw try #require(cfError?.takeRetainedValue())
    }
    return key
  }

  internal static func makeSelfSignedCertificate(
    privateKey: SecKey,
    kind: KeyKind,
    keyUsageByte: UInt8
  ) throws -> Data {
    try makeSelfSignedCertificate(
      privateKey: privateKey, kind: kind,
      profile: .standard(keyUsageByte: keyUsageByte, extendedKeyUsageOids: [])
    )
  }

  internal static func makeSelfSignedCertificate(
    privateKey: SecKey,
    kind: KeyKind,
    keyUsageByte: UInt8,
    extendedKeyUsageOids: [String]
  ) throws -> Data {
    try makeSelfSignedCertificate(
      privateKey: privateKey, kind: kind,
      profile: .standard(keyUsageByte: keyUsageByte, extendedKeyUsageOids: extendedKeyUsageOids)
    )
  }

  internal static func makeSelfSignedCertificate(
    privateKey: SecKey,
    kind: KeyKind,
    profile: ExtensionProfile
  ) throws -> Data {
    let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
    var cfError: Unmanaged<CFError>?
    let publicKeyBytes = try #require(
      SecKeyCopyExternalRepresentation(publicKey, &cfError) as Data?
    )
    let descriptors = Self.descriptors(for: kind)
    let tbs = Self.makeTbsCertificate(
      publicKeyBytes: publicKeyBytes, descriptors: descriptors, profile: profile
    )
    let certSig = try #require(
      SecKeyCreateSignature(privateKey, descriptors.secSigAlg, tbs as CFData, &cfError) as Data?
    )
    return DerEncoder.sequence([
      tbs, descriptors.sigAlg, DerEncoder.tlv(DerValues.tagBitString, Data([0x00]) + certSig),
    ])
  }

  private static func descriptors(for kind: KeyKind) -> AlgorithmDescriptors {
    switch kind {
    case .ecP256:
      return AlgorithmDescriptors(
        spkiAlg: DerEncoder.sequence([
          DerEncoder.objectIdentifier(Self.ecPublicKeyOid),
          DerEncoder.objectIdentifier(Self.secp256r1Oid),
        ]),
        sigAlg: DerEncoder.sequence([DerEncoder.objectIdentifier(Self.ecdsaSha256Oid)]),
        secSigAlg: .ecdsaSignatureMessageX962SHA256
      )

    case .ecP384:
      return AlgorithmDescriptors(
        spkiAlg: DerEncoder.sequence([
          DerEncoder.objectIdentifier(Self.ecPublicKeyOid),
          DerEncoder.objectIdentifier(Self.secp384r1Oid),
        ]),
        sigAlg: DerEncoder.sequence([DerEncoder.objectIdentifier(Self.ecdsaSha384Oid)]),
        secSigAlg: .ecdsaSignatureMessageX962SHA384
      )

    case .rsa2048, .rsa3072:
      return AlgorithmDescriptors(
        spkiAlg: DerEncoder.sequence([
          DerEncoder.objectIdentifier(Self.rsaEncryptionOid),
          DerEncoder.tlv(DerValues.tagNull, Data()),
        ]),
        sigAlg: DerEncoder.sequence([
          DerEncoder.objectIdentifier(Self.rsaSha256Oid),
          DerEncoder.tlv(DerValues.tagNull, Data()),
        ]),
        secSigAlg: .rsaSignatureMessagePKCS1v15SHA256
      )
    }
  }

  private static func makeTbsCertificate(
    publicKeyBytes: Data,
    descriptors: AlgorithmDescriptors,
    profile: ExtensionProfile
  ) -> Data {
    let subject = DerEncoder.sequence([
      DerEncoder.setOf([
        DerEncoder.sequence([
          DerEncoder.objectIdentifier(Self.commonNameOid),
          DerEncoder.tlv(DerValues.tagUtf8String, Data("DOE JANE".utf8)),
        ])
      ])
    ])
    let spki = DerEncoder.sequence([
      descriptors.spkiAlg,
      DerEncoder.tlv(DerValues.tagBitString, Data([0x00]) + publicKeyBytes),
    ])
    let extensionEntries = Self.makeExtensionEntries(profile: profile)
    return DerEncoder.sequence([
      DerEncoder.tlv(DerValues.tagContext0Constructed, DerEncoder.integer(Self.x509V3Version)),
      DerEncoder.integer(1),
      descriptors.sigAlg,
      subject,
      DerEncoder.sequence([
        DerEncoder.tlv(DerValues.tagUtcTime, Data("250101000000Z".utf8)),
        DerEncoder.tlv(DerValues.tagUtcTime, Data("350101000000Z".utf8)),
      ]),
      subject,
      spki,
      DerEncoder.tlv(DerValues.tagContext3Constructed, DerEncoder.sequence(extensionEntries)),
    ])
  }

  private static func makeExtensionEntries(profile: ExtensionProfile) -> [Data] {
    let basicConstraintsValue =
      profile.isCA
      ? DerEncoder.sequence([DerEncoder.tlv(DerValues.tagBoolean, Data([DerValues.booleanTrue]))])
      : DerEncoder.sequence([])
    var entries = [
      DerEncoder.sequence([
        DerEncoder.objectIdentifier(Self.basicConstraintsOid),
        DerEncoder.tlv(DerValues.tagBoolean, Data([DerValues.booleanTrue])),
        DerEncoder.tlv(DerValues.tagOctetString, basicConstraintsValue),
      ])
    ]
    let keyUsageBits: Data? =
      profile.rawKeyUsageBitStringOverride
      ?? profile.keyUsageByte.map { byte in
        let unusedBits = byte == 0 ? 0 : UInt8(byte.trailingZeroBitCount)
        return Data([unusedBits, byte])
      }
    if let keyUsageBits {
      entries.append(
        DerEncoder.sequence([
          DerEncoder.objectIdentifier(Self.keyUsageOid),
          DerEncoder.tlv(DerValues.tagBoolean, Data([DerValues.booleanTrue])),
          DerEncoder.tlv(
            DerValues.tagOctetString,
            DerEncoder.tlv(DerValues.tagBitString, keyUsageBits)
          ),
        ])
      )
    }
    entries.append(contentsOf: Self.makeEkuExtensions(profile: profile))
    return entries
  }

  private static func makeEkuExtensions(profile: ExtensionProfile) -> [Data] {
    guard
      profile.includeEmptyExtendedKeyUsage
        || !profile.extendedKeyUsageOids.isEmpty
        || !profile.rawExtraExtendedKeyUsageEntries.isEmpty
    else {
      return []
    }
    var ekuFields = [DerEncoder.objectIdentifier(SignOids.extendedKeyUsage)]
    if profile.criticalExtendedKeyUsage {
      ekuFields.append(DerEncoder.tlv(DerValues.tagBoolean, Data([DerValues.booleanTrue])))
    }
    let encodedPurposes =
      profile.extendedKeyUsageOids.map { oid in DerEncoder.objectIdentifier(oid) }
      + profile.rawExtraExtendedKeyUsageEntries
    ekuFields.append(
      DerEncoder.tlv(DerValues.tagOctetString, DerEncoder.sequence(encodedPurposes))
    )
    let ekuExtension = DerEncoder.sequence(ekuFields)
    return profile.duplicateExtendedKeyUsage ? [ekuExtension, ekuExtension] : [ekuExtension]
  }
}
