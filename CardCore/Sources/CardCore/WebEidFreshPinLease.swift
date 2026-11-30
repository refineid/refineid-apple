// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

/// Digest-bound, single-ceremony lease written synchronously to an immutable
/// per-ceremony file in the shared App Group container by the iOS Safari
/// Web eID extension before calling `SecKeyCreateSignature`.
///
/// Binding the lease to `SHA-256(H(H(origin) || H(challengeNonce)))` guarantees
/// that only the exact Web eID signing operation matches the lease. Every
/// persisted lease carries an explicit required ``State`` (`active`,
/// `consumed`, or `revoked`); missing or `null` states fail decoding closed.
public struct WebEidFreshPinLease: Codable, Equatable, Sendable {
  /// Explicit persisted lifecycle state for one Web eID ceremony lease.
  public enum State: String, Codable, Equatable, Sendable {
    /// Lease is live until `expiresAt` and eligible for a single receipt.
    case active = "active"

    /// Lease receipt has already been claimed by Safari; no second receipt may
    /// ever be published or consumed for this lease.
    case consumed = "consumed"

    /// Safari explicitly cancelled or timed out this ceremony.
    case revoked = "revoked"
  }

  private enum CodingKeys: String, CodingKey {
    case leaseID = "leaseID"
    case digestSHA256 = "digestSHA256"
    case expiresAt = "expiresAt"
    case state = "state"
    case cancellationKeyHash = "cancellationKeyHash"
  }

  /// Unique identifier for one in-Safari Web eID authentication ceremony.
  public let leaseID: UUID

  /// SHA-256 hash of the card-signing digest `H(H(origin) || H(challengeNonce))`.
  public let digestSHA256: Data

  /// Wall-clock expiry matching the Web eID signing deadline.
  public let expiresAt: Date

  /// Persisted lifecycle state (`active`, `consumed`, or `revoked`).
  public let state: State

  /// Optional SHA-256 hash of `(requestId, origin, tabId)` enabling cross-process
  /// cancellation revocation without storing plaintext origin or request metadata.
  public let cancellationKeyHash: Data?

  /// Whether Safari explicitly revoked this lease.
  public var isRevoked: Bool {
    state == .revoked
  }

  /// Creates an active lease bound to `signingDigest` (stored only as its SHA-256 hash).
  public init(
    leaseID: UUID,
    signingDigest: Data,
    expiresAt: Date,
    cancellationKeyHash: Data? = nil
  ) {
    self.leaseID = leaseID
    self.digestSHA256 = Data(SHA256.hash(data: signingDigest))
    self.expiresAt = expiresAt
    self.state = .active
    self.cancellationKeyHash = cancellationKeyHash
  }

  internal init(
    leaseID: UUID,
    digestSHA256: Data,
    expiresAt: Date,
    cancellationKeyHash: Data?
  ) {
    self.leaseID = leaseID
    self.digestSHA256 = digestSHA256
    self.expiresAt = expiresAt
    self.state = .active
    self.cancellationKeyHash = cancellationKeyHash
  }

  private init(
    leaseID: UUID,
    digestSHA256: Data,
    expiresAt: Date,
    state: State,
    cancellationKeyHash: Data?
  ) {
    self.leaseID = leaseID
    self.digestSHA256 = digestSHA256
    self.expiresAt = expiresAt
    self.state = state
    self.cancellationKeyHash = cancellationKeyHash
  }

  /// Decodes a persisted lease, requiring an explicit `state` and exact 32-byte hashes.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let decodedLeaseID = try container.decode(UUID.self, forKey: .leaseID)
    let decodedDigest = try container.decode(Data.self, forKey: .digestSHA256)
    let decodedExpiry = try container.decode(Date.self, forKey: .expiresAt)
    let decodedState = try container.decode(State.self, forKey: .state)
    let decodedCancelHash = try container.decodeIfPresent(Data.self, forKey: .cancellationKeyHash)
    guard decodedDigest.count == WebEidValues.freshPinDigestByteCount else {
      throw DecodingError.dataCorruptedError(
        forKey: .digestSHA256,
        in: container,
        debugDescription: "WebEidFreshPinLease digestSHA256 must be 32 bytes"
      )
    }
    if let decodedCancelHash, decodedCancelHash.count != WebEidValues.freshPinDigestByteCount {
      throw DecodingError.dataCorruptedError(
        forKey: .cancellationKeyHash,
        in: container,
        debugDescription: "WebEidFreshPinLease cancellationKeyHash must be 32 bytes"
      )
    }
    self.leaseID = decodedLeaseID
    self.digestSHA256 = decodedDigest
    self.expiresAt = decodedExpiry
    self.state = decodedState
    self.cancellationKeyHash = decodedCancelHash
  }

  /// Computes a canonical length-prefixed 32-byte SHA-256 hash of
  /// `(requestId, origin, tabId)` for cross-process cancellation lookup.
  public static func cancellationKeyHash(
    requestId: String,
    origin: String,
    tabId: Int?
  ) -> Data {
    let fields = [requestId, origin, tabId.map(String.init) ?? "none"]
    var payload = Data()
    for field in fields {
      let bytes = Data(field.utf8)
      var length = UInt32(bytes.count).bigEndian
      withUnsafeBytes(of: &length) { raw in payload.append(contentsOf: raw) }
      payload.append(bytes)
    }
    return Data(SHA256.hash(data: payload))
  }

  /// Returns a revoked copy preserving `leaseID` and `digestSHA256` so in-flight
  /// token retries recognize cancellation instead of falling back to mTLS.
  public func revoked() -> Self {
    Self(
      leaseID: leaseID,
      digestSHA256: digestSHA256,
      expiresAt: expiresAt,
      state: .revoked,
      cancellationKeyHash: cancellationKeyHash
    )
  }

  /// Returns a consumed copy recorded atomically when Safari claims the single-use
  /// receipt, preventing any second receipt publication for this lease.
  public func consumed() -> Self {
    Self(
      leaseID: leaseID,
      digestSHA256: digestSHA256,
      expiresAt: expiresAt,
      state: .consumed,
      cancellationKeyHash: cancellationKeyHash
    )
  }

  /// Whether `signingDigest` matches this lease's SHA-256 digest binding.
  public func matches(signingDigest: Data) -> Bool {
    Data(SHA256.hash(data: signingDigest)) == digestSHA256
  }
}
