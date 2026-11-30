// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

/// Single-use positive confirmation written synchronously by
/// `RefineIDTokenExtension` after completing a fresh-PIN signature under a
/// matched ``WebEidFreshPinLease``.
///
/// Safari consumes this receipt atomically once after `SecKeyCreateSignature`
/// returns and refuses to release the Web eID response unless the receipt
/// matches the ceremony `leaseID`, signing digest, produced signature, and
/// selected leaf certificate. A failed lease read or warm PIN cache therefore
/// cannot result in silent Web eID authentication.
///
/// Trust boundary: only the team-signed RefineID app, Safari extension, and
/// card token extension hold `group.fi.refineid.RefineID`; all three are
/// trusted members of RefineID's own application group, and the receipt
/// protects against unintentional silent cached-PIN reuse inside the token
/// extension rather than mutually untrusted group members.
public struct WebEidFreshPinReceipt: Codable, Equatable, Sendable {
  private enum CodingKeys: String, CodingKey {
    case leaseID = "leaseID"
    case digestSHA256 = "digestSHA256"
    case signatureSHA256 = "signatureSHA256"
    case certificateSHA256 = "certificateSHA256"
  }

  /// Ceremony identifier matching the active ``WebEidFreshPinLease``.
  public let leaseID: UUID

  /// SHA-256 hash of the card-signing digest signed by the token.
  public let digestSHA256: Data

  /// SHA-256 hash of the wire signature returned from `SecKeyCreateSignature`.
  public let signatureSHA256: Data

  /// SHA-256 hash of the token's authentication leaf certificate DER bytes.
  public let certificateSHA256: Data

  /// Creates a positive confirmation receipt for a fresh-PIN signature.
  public init(
    leaseID: UUID,
    signingDigest: Data,
    signature: Data,
    certificateSHA256: Data
  ) {
    self.leaseID = leaseID
    self.digestSHA256 = Data(SHA256.hash(data: signingDigest))
    self.signatureSHA256 = Data(SHA256.hash(data: signature))
    self.certificateSHA256 = certificateSHA256
  }

  /// Decodes a persisted receipt, validating that every SHA-256 field is 32 bytes.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let decodedLeaseID = try container.decode(UUID.self, forKey: .leaseID)
    let decodedDigest = try container.decode(Data.self, forKey: .digestSHA256)
    let decodedSignature = try container.decode(Data.self, forKey: .signatureSHA256)
    let decodedCertificate = try container.decode(Data.self, forKey: .certificateSHA256)
    let expectedCount = WebEidValues.freshPinDigestByteCount
    guard
      decodedDigest.count == expectedCount,
      decodedSignature.count == expectedCount,
      decodedCertificate.count == expectedCount
    else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: container.codingPath,
          debugDescription: "WebEidFreshPinReceipt SHA-256 fields must each be 32 bytes"
        )
      )
    }
    self.leaseID = decodedLeaseID
    self.digestSHA256 = decodedDigest
    self.signatureSHA256 = decodedSignature
    self.certificateSHA256 = decodedCertificate
  }

  /// Verifies that this receipt positively attests `lease`, `signature`, and `certificateDER`.
  public func matches(
    lease: WebEidFreshPinLease,
    signature: Data,
    certificateDER: Data
  ) -> Bool {
    leaseID == lease.leaseID
      && digestSHA256 == lease.digestSHA256
      && signatureSHA256 == Data(SHA256.hash(data: signature))
      && certificateSHA256 == Data(SHA256.hash(data: certificateDER))
  }
}
