// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

/// Digest-bound, single-ceremony lease written synchronously to an immutable
/// per-ceremony file in the shared App Group container by the iOS Safari
/// Web eID extension before calling `SecKeyCreateSignature`.
///
/// Binding the lease to `SHA-256(H(H(origin) || H(challengeNonce)))` guarantees
/// that only the exact Web eID signing operation matches the lease, while the
/// token extension also writes a single-use ``WebEidFreshPinReceipt`` confirming
/// fresh-PIN authorization before Safari releases any signature.
public struct WebEidFreshPinLease: Codable, Equatable, Sendable {
  private enum CodingKeys: String, CodingKey {
    case leaseID = "leaseID"
    case digestSHA256 = "digestSHA256"
    case expiresAt = "expiresAt"
  }

  /// Unique identifier for one in-Safari Web eID authentication ceremony.
  public let leaseID: UUID

  /// SHA-256 hash of the card-signing digest `H(H(origin) || H(challengeNonce))`.
  public let digestSHA256: Data

  /// Wall-clock expiry matching the Web eID signing deadline.
  public let expiresAt: Date

  /// Creates a lease bound to `signingDigest` (stored only as its SHA-256 hash).
  public init(leaseID: UUID, signingDigest: Data, expiresAt: Date) {
    self.leaseID = leaseID
    self.digestSHA256 = Data(SHA256.hash(data: signingDigest))
    self.expiresAt = expiresAt
  }

  /// Decodes a persisted lease, rejecting truncated or oversized digest fields.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let decodedLeaseID = try container.decode(UUID.self, forKey: .leaseID)
    let decodedDigest = try container.decode(Data.self, forKey: .digestSHA256)
    let decodedExpiry = try container.decode(Date.self, forKey: .expiresAt)
    guard decodedDigest.count == WebEidValues.freshPinDigestByteCount else {
      throw DecodingError.dataCorruptedError(
        forKey: .digestSHA256,
        in: container,
        debugDescription: "WebEidFreshPinLease digestSHA256 must be 32 bytes"
      )
    }
    self.leaseID = decodedLeaseID
    self.digestSHA256 = decodedDigest
    self.expiresAt = decodedExpiry
  }

  /// Whether `signingDigest` matches this lease's SHA-256 digest binding.
  public func matches(signingDigest: Data) -> Bool {
    Data(SHA256.hash(data: signingDigest)) == digestSHA256
  }
}
