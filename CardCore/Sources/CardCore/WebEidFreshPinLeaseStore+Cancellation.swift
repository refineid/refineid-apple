// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Cross-process cancellation tombstones, lease termination, and liveness
/// queries for ``WebEidFreshPinLeaseStore``.
extension WebEidFreshPinLeaseStore {
  private static func revokeMatchingLeasesLocked(
    in directory: URL,
    cancellationKeyHash: Data
  ) -> Int {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
      return 0
    }
    var revokedCount = 0
    for name in names where Self.isLeaseFileName(name) {
      let url = directory.appendingPathComponent(name, isDirectory: false)
      guard
        let expectedID = Self.leaseID(fromLeaseFileName: name),
        let lease = Self.decodeLease(at: url),
        lease.leaseID == expectedID,
        lease.state == .active,
        lease.cancellationKeyHash == cancellationKeyHash,
        let encoded = try? JSONEncoder().encode(lease.revoked()),
        Self.writePrivateReplacing(encoded, to: url)
      else {
        continue
      }
      revokedCount += 1
    }
    return revokedCount
  }

  private static func isLeaseFileRevokedOrCorruptLocked(in directory: URL, leaseID: UUID) -> Bool {
    let leaseURL = Self.leaseFileURL(in: directory, leaseID: leaseID)
    switch Self.readPrivateFile(at: leaseURL) {
    case .missing:
      return false

    case .unreadable:
      return true

    case .data(let bytes):
      guard
        let lease = try? JSONDecoder().decode(WebEidFreshPinLease.self, from: bytes),
        lease.leaseID == leaseID
      else {
        return true
      }
      return lease.state == .revoked
    }
  }

  /// Leaves a terminal tombstone (`revoked` or already `consumed`) on disk on
  /// ceremony exit so delayed CTK retries for the same digest abort instead of
  /// falling back to cached mTLS, until swept after expiry + grace.
  public func terminateLease(leaseID: UUID) {
    _ = revokeLease(leaseID: leaseID)
  }

  /// Removes only this ceremony's immutable lease file under the exclusive lock
  /// (internal test helper; production code preserves terminal tombstones via `terminateLease`).
  internal func removeLease(leaseID: UUID) {
    guard
      let directory = resolvedDirectory(),
      Self.directoryStatus(at: directory) == .exists
    else { return }
    _ = Self.withStoreLock(in: directory, exclusive: true) {
      unlink(Self.leaseFileURL(in: directory, leaseID: leaseID).path)
    }
  }

  /// Persists a cross-process early/live cancellation tombstone and revokes
  /// every matching active lease atomically under `LOCK_EX`.
  @discardableResult
  public func recordCancellation(
    cancellationKeyHash: Data,
    ttlSeconds: TimeInterval = TimeInterval(WebEidValues.earlyCancelRetentionSeconds),
    now: () -> Date = Date.init
  ) -> Int {
    guard
      cancellationKeyHash.count == WebEidValues.freshPinDigestByteCount,
      let directory = resolvedDirectory(),
      Self.ensurePrivateDirectory(directory)
    else {
      return 0
    }
    return Self.withStoreLock(in: directory, exclusive: true) {
      let currentNow = now()
      let boundedTtl = min(
        max(1, ttlSeconds),
        WebEidValues.maximumBridgeTimeoutSeconds + WebEidValues.responseDeliveryGraceSeconds
      )
      let record = CancellationRecord(expiresAt: currentNow.addingTimeInterval(boundedTtl))
      if let encoded = try? JSONEncoder().encode(record) {
        let cancelURL = Self.cancelFileURL(in: directory, cancellationKeyHash: cancellationKeyHash)
        _ = Self.writePrivateReplacing(encoded, to: cancelURL)
      }
      return Self.revokeMatchingLeasesLocked(
        in: directory,
        cancellationKeyHash: cancellationKeyHash
      )
    } ?? 0
  }

  /// Revokes every active lease matching `cancellationKeyHash`.
  @discardableResult
  public func revokeMatchingLeases(cancellationKeyHash: Data) -> Int {
    guard
      cancellationKeyHash.count == WebEidValues.freshPinDigestByteCount,
      let directory = resolvedDirectory(),
      Self.directoryStatus(at: directory) == .exists
    else {
      return 0
    }
    return Self.withStoreLock(in: directory, exclusive: true) {
      Self.revokeMatchingLeasesLocked(in: directory, cancellationKeyHash: cancellationKeyHash)
    } ?? 0
  }

  /// Whether `leaseID` is present, active, unexpired, and digest-matched.
  public func isLeaseActive(
    leaseID: UUID,
    matchingDigest signingDigest: Data,
    now: () -> Date = Date.init
  ) -> Bool {
    guard
      let directory = resolvedDirectory(),
      Self.directoryStatus(at: directory) == .exists
    else {
      return false
    }
    return Self.withStoreLock(in: directory, exclusive: false) {
      let currentNow = now()
      let target = Self.leaseFileURL(in: directory, leaseID: leaseID)
      guard let lease = Self.decodeLease(at: target) else { return false }
      return lease.leaseID == leaseID
        && lease.state == .active
        && lease.expiresAt > currentNow
        && !Self.isLeaseCancelledLocked(lease, in: directory, now: currentNow)
        && lease.matches(signingDigest: signingDigest)
    } ?? false
  }

  /// Whether `leaseID` was revoked or `cancellationKeyHash` has a live
  /// cross-process cancellation tombstone on disk.
  public func isCancelledOrRevoked(
    leaseID: UUID?,
    cancellationKeyHash: Data?,
    now: () -> Date = Date.init
  ) -> Bool {
    guard
      let directory = resolvedDirectory(),
      Self.directoryStatus(at: directory) == .exists
    else {
      return false
    }
    return Self.withStoreLock(in: directory, exclusive: false) {
      let currentNow = now()
      if let leaseID, Self.isLeaseFileRevokedOrCorruptLocked(in: directory, leaseID: leaseID) {
        return true
      }
      if let cancellationKeyHash,
        cancellationKeyHash.count == WebEidValues.freshPinDigestByteCount,
        Self.hasActiveCancellationLocked(
          in: directory,
          cancellationKeyHash: cancellationKeyHash,
          now: currentNow
        )
      {
        return true
      }
      return false
    } ?? false
  }
}
