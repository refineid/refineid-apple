// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Authentication Extended Key Usage (RFC 5280 §4.2.1.12) parsing for
/// ``CertificateFacts``.
extension CertificateFacts {
  /// Evaluates an `extKeyUsage` extension for end-entity client authentication.
  ///
  /// Returns `nil` when `entry` is not `id-ce-extKeyUsage`. When present, the
  /// extension must be well-formed and include `id-kp-clientAuth` or
  /// `anyExtendedKeyUsage`; a purpose-restricted certificate (such as
  /// timestamping-only or document-signing-only) returns `.incompatible`.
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
      guard purpose.tag == DerValues.tagObjectIdentifier else { return .invalid }
      sawPurpose = true
      let encodedOid = list.data(of: purpose)
      if encodedOid == clientAuth || encodedOid == anyUsage {
        permitsClientAuth = true
      }
    }
    guard sawPurpose, list.isAtEnd else { return .invalid }
    return permitsClientAuth ? .compatible : .incompatible
  }
}
