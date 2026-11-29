// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

/// Digest-bound, single-ceremony lease written synchronously to an immutable
/// per-ceremony file in the shared App Group container by the iOS Safari
/// Web eID extension before calling `SecKeyCreateSignature`.
///
/// Binding the lease to `SHA-256(H(H(origin) || H(challengeNonce)))` guarantees
/// that only the exact Web eID signing operation matches the lease. When Safari
/// cancels or times out before `SecKeyCreateSignature` returns, it atomically
/// marks the lease revoked (`isRevoked == true`) so in-flight token callbacks
/// abort with cancellation instead of falling through to cache-eligible signing.
public struct WebEidFreshPinLease: Codable, Equatable, Sendable {
  private enum CodingKeys: String, CodingKey {
    case leaseID = "leaseID"
    case digestSHA256 = "digestSHA256"
    case expiresAt = "expiresAt"
    case isRevoked = "isRevoked"
  }

  /// Unique identifier for one in-Safari Web eID authentication ceremony.
  public let leaseID: UUID

  /// SHA-256 hash of the card-signing digest `H(H(origin) || H(challengeNonce))`.
  public let digestSHA256: Data

  /// Wall-clock expiry matching the Web eID signing deadline.
  public let expiresAt: Date

  /// Whether Safari explicitly cancelled or timed out this ceremony.
  public let isRevoked: Bool

  /// Creates an active lease bound to `signingDigest` (stored only as its SHA-256 hash).
  public init(leaseID: UUID, signingDigest: Data, expiresAt: Date) {
    self.leaseID = leaseID
    self.digestSHA256 = Data(SHA256.hash(data: signingDigest))
    self.expiresAt = expiresAt
    self.isRevoked = false
  }

  private init(leaseID: UUID, digestSHA256: Data, expiresAt: Date, isRevoked: Bool) {
    self.leaseID = leaseID
    self.digestSHA256 = digestSHA256
    self.expiresAt = expiresAt
    self.isRevoked = isRevoked
  }

  /// Decodes a persisted lease, rejecting truncated or oversized digest fields.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let decodedLeaseID = try container.decode(UUID.self, forKey: .leaseID)
    let decodedDigest = try container.decode(Data.self, forKey: .digestSHA256)
    let decodedExpiry = try container.decode(Date.self, forKey: .expiresAt)
    let decodedRevoked = try container.decodeIfPresent(Bool.self, forKey: .isRevoked) ?? false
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
    self.isRevoked = decodedRevoked
  }

  /// Returns a revoked copy preserving `leaseID` and `digestSHA256` so in-flight
  /// token retries recognize cancellation instead of falling back to mTLS.
  public func revoked() -> Self {
    Self(
      leaseID: leaseID,
      digestSHA256: digestSHA256,
      expiresAt: expiresAt,
      isRevoked: true
    )
  }

  /// Whether `signingDigest` matches this lease's SHA-256 digest binding.
  public func matches(signingDigest: Data) -> Bool {
    Data(SHA256.hash(data: signingDigest)) == digestSHA256
  }
}
