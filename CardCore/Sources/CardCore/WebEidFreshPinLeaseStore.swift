// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Synchronous, sandbox-authenticated App Group store for per-ceremony
/// ``WebEidFreshPinLease`` and ``WebEidFreshPinReceipt`` files.
///
/// All state transitions serialize cross-process via non-blocking bounded
/// `flock` on the never-unlinked lock file in the `0700` App Group directory,
/// sampling wall-clock time inside the lock. Terminal lease tombstones remain
/// on disk through the CTK retry window so delayed callbacks abort instead of
/// falling back to cached mTLS.
public final class WebEidFreshPinLeaseStore: Sendable {
  /// Outcome of attempting to publish a new active lease.
  public enum WriteResult: Equatable, Sendable {
    /// A matching cross-process cancellation tombstone already existed.
    case cancelled

    /// Container/lock/file I/O failed or lease was invalid/expired/duplicate.
    case storageFailure

    /// Lease was published exclusively and clamped to the maximum TTL.
    case written
  }

  /// Outcome of attempting to revoke a persisted lease file.
  public enum RevocationResult: Equatable, Sendable {
    /// Lease file had already been unlinked; nothing recreated.
    case notFound

    /// Lease is now in a terminal persisted state (`revoked` or `consumed`).
    case revoked

    /// Container, directory access, lock, or file I/O failed.
    case storageFailure
  }

  /// Result of scanning Web eID fresh-PIN lease files under a shared read lock.
  public struct ActiveLeaseSnapshot: Equatable, Sendable {
    /// Empty snapshot when no lease files exist.
    public static let empty = Self(
      activeLeaseExpiries: [:],
      terminatedLeaseIDs: [],
      hasIncompleteInspection: false,
      matchedLease: nil,
      matchedTerminatedLease: false
    )

    /// Fail-closed snapshot when the lease directory cannot be locked or read.
    public static let failClosed = Self(
      activeLeaseExpiries: [:],
      terminatedLeaseIDs: [],
      hasIncompleteInspection: true,
      matchedLease: nil,
      matchedTerminatedLease: false
    )

    /// Expiry timestamps keyed by identifier for all live, unexpired, active leases.
    public let activeLeaseExpiries: [UUID: Date]

    /// Identifiers of all revoked, consumed, or expired leases observed on disk.
    public let terminatedLeaseIDs: Set<UUID>

    /// True when the directory or any lease file was unreadable, corrupt, or
    /// failed filename-to-ID validation (withholds any positive `matchedLease`).
    public let hasIncompleteInspection: Bool

    /// The single live, unexpired, active lease matching the requested signing
    /// digest when inspection was complete and unambiguous; `nil` otherwise.
    public let matchedLease: WebEidFreshPinLease?

    /// True when a readable lease matching the requested signing digest was
    /// revoked, already consumed, or expired (prevents fallback to mTLS caching).
    public let matchedTerminatedLease: Bool

    /// Identifiers of all currently live, unexpired, active leases on disk.
    public var activeLeaseIDs: Set<UUID> {
      Set(activeLeaseExpiries.keys)
    }

    /// True when at least one live, unexpired, active lease exists on disk.
    public var hasActiveLease: Bool {
      !activeLeaseExpiries.isEmpty
    }

    /// True when silent cached PIN 1 reuse must be suppressed.
    public var suppressesCachedPin1: Bool {
      hasIncompleteInspection || hasActiveLease || matchedTerminatedLease
    }
  }

  /// Shared production store backed by `group.fi.refineid.RefineID`.
  public static let shared = WebEidFreshPinLeaseStore(
    directoryProvider: WebEidFreshPinLeaseStore.defaultDirectory
  )

  internal static let maxLeaseFileBytes = 4_096
  internal static let readBufferBytes = 1_024

  private let directoryProvider: @Sendable () -> URL?

  /// Creates a store rooted at `directory` for isolated unit testing.
  public init(directory: URL) {
    self.directoryProvider = { directory }
  }

  private init(directoryProvider: @escaping @Sendable () -> URL?) {
    self.directoryProvider = directoryProvider
  }

  private static func defaultDirectory() -> URL? {
    FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: WebEidValues.appGroupIdentifier)?
      .appendingPathComponent(WebEidValues.bridgeDirectoryName, isDirectory: true)
  }

  /// Exclusively persists a new unexpired active lease after verifying no
  /// cross-process cancellation tombstone matches `lease.cancellationKeyHash`.
  @discardableResult
  public func writeLease(
    _ lease: WebEidFreshPinLease,
    now: () -> Date = Date.init
  ) -> WriteResult {
    guard
      lease.state == .active,
      let directory = directoryProvider(),
      Self.ensurePrivateDirectory(directory)
    else {
      return .storageFailure
    }
    return Self.withStoreLock(in: directory, exclusive: true) {
      let currentNow = now()
      guard lease.expiresAt > currentNow else { return .storageFailure }
      Self.sweepStaleFiles(in: directory, now: currentNow)
      if let cancelHash = lease.cancellationKeyHash,
        Self.hasActiveCancellationLocked(
          in: directory,
          cancellationKeyHash: cancelHash,
          now: currentNow
        )
      {
        return .cancelled
      }
      let maxExpiry = currentNow.addingTimeInterval(
        WebEidValues.maximumBridgeTimeoutSeconds + WebEidValues.responseDeliveryGraceSeconds
      )
      let clampedLease =
        lease.expiresAt > maxExpiry
        ? WebEidFreshPinLease(
          leaseID: lease.leaseID,
          digestSHA256: lease.digestSHA256,
          expiresAt: maxExpiry,
          cancellationKeyHash: lease.cancellationKeyHash
        )
        : lease
      guard let encoded = try? JSONEncoder().encode(clampedLease) else {
        return .storageFailure
      }
      let target = Self.leaseFileURL(in: directory, leaseID: lease.leaseID)
      return Self.writePrivateExclusive(encoded, to: target) ? .written : .storageFailure
    } ?? .storageFailure
  }

  /// Atomically marks an existing active lease revoked without ever recreating
  /// a lease already unlinked, distinguishing `ENOENT` from access errors.
  @discardableResult
  public func revokeLease(leaseID: UUID) -> RevocationResult {
    guard let directory = directoryProvider() else { return .storageFailure }
    switch Self.directoryStatus(at: directory) {
    case .missing:
      return .notFound

    case .inaccessible:
      return .storageFailure

    case .exists:
      break
    }
    return Self.withStoreLock(in: directory, exclusive: true) {
      let target = Self.leaseFileURL(in: directory, leaseID: leaseID)
      switch Self.readPrivateFile(at: target) {
      case .missing:
        return .notFound

      case .unreadable:
        return .storageFailure

      case .data(let bytes):
        guard
          let current = try? JSONDecoder().decode(WebEidFreshPinLease.self, from: bytes),
          current.leaseID == leaseID
        else {
          return .storageFailure
        }
        if current.state != .active {
          return .revoked
        }
        guard let encoded = try? JSONEncoder().encode(current.revoked()) else {
          return .storageFailure
        }
        return Self.writePrivateReplacing(encoded, to: target) ? .revoked : .storageFailure
      }
    } ?? .storageFailure
  }

  /// Scans all per-ceremony lease files under a shared read lock without unlinking.
  public func inspectLeases(
    matchingDigest signingDigest: Data? = nil,
    now: () -> Date = Date.init
  ) -> ActiveLeaseSnapshot {
    guard let directory = directoryProvider() else { return .failClosed }
    switch Self.directoryStatus(at: directory) {
    case .missing:
      return .empty

    case .inaccessible:
      return .failClosed

    case .exists:
      break
    }
    return Self.withStoreLock(in: directory, exclusive: false) {
      let currentNow = now()
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
        return .failClosed
      }
      return Self.evaluateLeaseFiles(
        names.filter(Self.isLeaseFileName),
        in: directory,
        matchingDigest: signingDigest,
        now: currentNow
      )
    } ?? .failClosed
  }

  /// Exclusively writes the token extension's positive fresh-PIN receipt ONLY
  /// while the matching lease file is still active, unexpired, and digest-matched.
  @discardableResult
  public func writeReceipt(
    _ receipt: WebEidFreshPinReceipt,
    now: () -> Date = Date.init
  ) -> Bool {
    guard
      let directory = directoryProvider(),
      Self.ensurePrivateDirectory(directory),
      let encoded = try? JSONEncoder().encode(receipt)
    else {
      return false
    }
    return Self.withStoreLock(in: directory, exclusive: true) {
      let currentNow = now()
      let leaseURL = Self.leaseFileURL(in: directory, leaseID: receipt.leaseID)
      guard
        let lease = Self.decodeLease(at: leaseURL),
        lease.leaseID == receipt.leaseID,
        lease.state == .active,
        lease.expiresAt > currentNow,
        !Self.isLeaseCancelledLocked(lease, in: directory, now: currentNow),
        lease.digestSHA256 == receipt.digestSHA256
      else {
        return false
      }
      let target = Self.receiptFileURL(in: directory, leaseID: receipt.leaseID)
      return Self.writePrivateExclusive(encoded, to: target)
    } ?? false
  }

  /// Crash-consistently validates the active lease and receipt, persists the
  /// lease as `.consumed`, and only then unlinks the single-use receipt file.
  public func takeReceipt(
    leaseID: UUID,
    now: () -> Date = Date.init
  ) -> WebEidFreshPinReceipt? {
    guard
      let directory = directoryProvider(),
      Self.directoryStatus(at: directory) == .exists
    else {
      return nil
    }
    let taken = Self.withStoreLock(in: directory, exclusive: true) { () -> WebEidFreshPinReceipt? in
      let currentNow = now()
      let leaseURL = Self.leaseFileURL(in: directory, leaseID: leaseID)
      guard
        let lease = Self.decodeLease(at: leaseURL),
        lease.leaseID == leaseID,
        lease.state == .active,
        lease.expiresAt > currentNow,
        !Self.isLeaseCancelledLocked(lease, in: directory, now: currentNow)
      else {
        return nil
      }
      let receiptURL = Self.receiptFileURL(in: directory, leaseID: leaseID)
      guard
        let data = Self.readPrivateData(at: receiptURL),
        let receipt = Self.decodeReceipt(from: data),
        receipt.leaseID == leaseID,
        receipt.digestSHA256 == lease.digestSHA256,
        let consumedEncoded = try? JSONEncoder().encode(lease.consumed()),
        Self.writePrivateReplacing(consumedEncoded, to: leaseURL)
      else {
        return nil
      }
      unlink(receiptURL.path)
      return receipt
    }
    if let inner = taken {
      return inner
    }
    return nil
  }

  /// Removes any unconsumed confirmation receipt for `leaseID` under the lock.
  public func removeReceipt(leaseID: UUID) {
    guard
      let directory = directoryProvider(),
      Self.directoryStatus(at: directory) == .exists
    else { return }
    _ = Self.withStoreLock(in: directory, exclusive: true) {
      unlink(Self.receiptFileURL(in: directory, leaseID: leaseID).path)
    }
  }

  internal func resolvedDirectory() -> URL? {
    directoryProvider()
  }
}
