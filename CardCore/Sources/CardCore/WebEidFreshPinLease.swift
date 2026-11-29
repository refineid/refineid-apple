// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

/// Digest-bound, single-ceremony lease written synchronously to the shared
/// App Group container by the iOS Safari Web eID extension before calling
/// `SecKeyCreateSignature`, and verified by the smart-card token extension.
///
/// Binding the lease to `SHA-256(H(H(origin) || H(challengeNonce)))` guarantees
/// that only the exact Web eID signing operation is treated as leased, that
/// cached `Pin1Memory` accepted values or another operation's staged candidate
/// can never satisfy it, and that normal Safari mTLS caching stays untouched.
public struct WebEidFreshPinLease: Codable, Equatable, Sendable {
  /// Unique identifier for one in-Safari Web eID authentication ceremony.
  public let leaseID: UUID

  /// SHA-256 hash of the card-signing digest `H(H(origin) || H(challengeNonce))`.
  public let digestSHA256: Data

  /// Wall-clock expiry matching the Web eID request deadline.
  public let expiresAt: Date

  /// Creates a lease bound to `signingDigest` (stored only as its SHA-256 hash).
  public init(leaseID: UUID, signingDigest: Data, expiresAt: Date) {
    self.leaseID = leaseID
    self.digestSHA256 = Data(SHA256.hash(data: signingDigest))
    self.expiresAt = expiresAt
  }

  /// Whether `signingDigest` matches this lease's SHA-256 digest binding.
  public func matches(signingDigest: Data) -> Bool {
    Data(SHA256.hash(data: signingDigest)) == digestSHA256
  }
}
