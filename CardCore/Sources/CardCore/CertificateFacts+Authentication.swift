// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Authentication KeyUsage (RFC 5280 §4.2.1.3) and Extended Key Usage
/// (RFC 5280 §4.2.1.12) parsing for ``CertificateFacts``.
extension CertificateFacts {
  private static let decipherOnlyKeyUsageBit = UInt8(1) << (UInt8.bitWidth - 1)
  private static let keyAgreementKeyUsageBit = UInt8(1) << 3
  private static let maxSingleByteKeyUsageContentLength = 2
  private static let twoByteKeyUsageContentLength = 3

  /// Evaluates authentication KeyUsage enforcing ITU-T X.690 §11.2.2 minimality
  /// and RFC 5280 §4.2.1.3's 9-bit range (including requiring `keyAgreement`
  /// whenever `decipherOnly` is asserted).
  internal static func authenticationKeyUsageVerdict(
    content: Data,
    unusedBits: UInt8,
    usages: UInt8,
    lastUsageByte: UInt8,
    assertsCaRole: Bool
  ) -> KeyUsageVerdict {
    guard
      lastUsageByte != 0,
      lastUsageByte & (UInt8(1) << unusedBits) != 0
    else { return .invalid }
    if content.count == Self.twoByteKeyUsageContentLength {
      guard
        lastUsageByte == Self.decipherOnlyKeyUsageBit,
        unusedBits == UInt8(UInt8.bitWidth - 1),
        usages & Self.keyAgreementKeyUsageBit != 0
      else { return .invalid }
    } else if content.count != Self.maxSingleByteKeyUsageContentLength {
      return .invalid
    }
    let permitsDigitalSignature = usages & Self.digitalSignatureKeyUsageBit != 0
    let assertsNonRepudiation = usages & Self.contentCommitmentKeyUsageBit != 0
    return permitsDigitalSignature && !assertsNonRepudiation && !assertsCaRole
      ? .compatible
      : .incompatible
  }

  /// Evaluates an `extKeyUsage` extension for end-entity client authentication.
  ///
  /// Returns `nil` when `entry` is not `id-ce-extKeyUsage`. When present, the
  /// extension and every OID element in its sequence must be DER-valid and
  /// include `id-kp-clientAuth` or `anyExtendedKeyUsage`; a valid
  /// purpose-restricted certificate returns `.incompatible`.
  internal static func authenticationExtendedKeyUsage(
    of entry: DerReader.Element,
    in der: Data
  ) -> KeyUsageVerdict? {
    var reader = DerReader(der, within: entry)
    guard let oid = reader.next() else { return .invalid }
    guard reader.data(of: oid) == DerEncoder.objectIdentifier(SignOids.extendedKeyUsage) else {
      return nil
    }
    guard let extnValue = Self.unwrapExtensionOctetString(from: &reader) else {
      return .invalid
    }
    return Self.evaluateAuthenticationPurposeList(in: der, within: extnValue)
  }

  private static func unwrapExtensionOctetString(
    from reader: inout DerReader
  ) -> DerReader.Element? {
    guard var value = reader.next() else { return nil }
    if value.tag == DerValues.tagBoolean {
      guard
        reader.contentData(of: value) == Data([DerValues.booleanTrue]),
        let following = reader.next()
      else {
        return nil
      }
      value = following
    }
    guard value.tag == DerValues.tagOctetString, reader.isAtEnd else {
      return nil
    }
    return value
  }

  private static func evaluateAuthenticationPurposeList(
    in der: Data,
    within extnValue: DerReader.Element
  ) -> KeyUsageVerdict {
    var wrapped = DerReader(der, within: extnValue)
    guard
      let purposes = wrapped.next(),
      purposes.tag == DerValues.tagSequence,
      wrapped.isAtEnd
    else {
      return .invalid
    }
    let clientAuth = DerEncoder.objectIdentifier(SignOids.clientAuthentication)
    let anyUsage = DerEncoder.objectIdentifier(SignOids.anyExtendedKeyUsage)
    var list = DerReader(der, within: purposes)
    var sawPurpose = false
    var permitsClientAuth = false
    while let purpose = list.next() {
      guard
        purpose.tag == DerValues.tagObjectIdentifier,
        Self.isValidDerObjectIdentifierContent(list.contentData(of: purpose))
      else {
        return .invalid
      }
      sawPurpose = true
      let encodedOid = list.data(of: purpose)
      if encodedOid == clientAuth || encodedOid == anyUsage {
        permitsClientAuth = true
      }
    }
    guard sawPurpose, list.isAtEnd else { return .invalid }
    return permitsClientAuth ? .compatible : .incompatible
  }

  /// Validates X.690 §8.19 DER OID content octets (non-empty, terminated
  /// base-128 subidentifiers, no non-minimal leading continuation octets).
  private static func isValidDerObjectIdentifierContent(_ content: Data) -> Bool {
    guard let last = content.last, last & DerValues.oidContinuationBit == 0 else {
      return false
    }
    var startingSubidentifier = true
    for byte in content {
      if startingSubidentifier, byte == DerValues.oidContinuationBit {
        return false
      }
      startingSubidentifier = (byte & DerValues.oidContinuationBit) == 0
    }
    return startingSubidentifier
  }
}
