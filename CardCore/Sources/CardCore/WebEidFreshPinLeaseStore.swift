// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Synchronous, sandbox-authenticated App Group store for immutable
/// per-ceremony ``WebEidFreshPinLease`` and ``WebEidFreshPinReceipt`` files
/// (`0700` directory, `0600` `O_NOFOLLOW`, exclusive `link` publication, and
/// atomic `rename`-based single-use receipt consumption).
///
/// Token-side readers never unlink lease files; Safari transitions cancelled or
/// timed-out ceremonies to `isRevoked == true` while `SecKeyCreateSignature`
/// drains, then unlinks only its own immutable filename in `defer`.
public final class WebEidFreshPinLeaseStore: Sendable {
  /// Result of scanning active Web eID fresh-PIN lease files.
  public struct ActiveLeaseSnapshot: Equatable, Sendable {
    /// Empty snapshot when no lease files exist.
    public static let empty = Self(
      activeLeaseIDs: [],
      hasIncompleteInspection: false,
      hasActiveLease: false,
      matchedLease: nil,
      matchedRevokedLease: false
    )

    /// Fail-closed snapshot when the lease directory cannot be read.
    public static let failClosed = Self(
      activeLeaseIDs: [],
      hasIncompleteInspection: true,
      hasActiveLease: false,
      matchedLease: nil,
      matchedRevokedLease: false
    )

    /// Identifiers of all currently unexpired, non-revoked valid leases on disk.
    public let activeLeaseIDs: Set<UUID>

    /// True when the directory or any lease file was unreadable, corrupt, or
    /// failed filename-to-ID validation (withholds any positive `matchedLease`).
    public let hasIncompleteInspection: Bool

    /// True when at least one unexpired, non-revoked lease exists on disk.
    public let hasActiveLease: Bool

    /// The single unexpired, non-revoked lease matching the requested signing
    /// digest when inspection was complete and unambiguous; `nil` otherwise.
    public let matchedLease: WebEidFreshPinLease?

    /// True when a readable lease file matching the requested signing digest
    /// was explicitly marked revoked by Safari cancellation or timeout.
    public let matchedRevokedLease: Bool

    /// True when silent cached PIN 1 reuse must be suppressed.
    public var suppressesCachedPin1: Bool {
      hasIncompleteInspection || hasActiveLease || matchedRevokedLease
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

  private static func evaluateLeaseFiles(
    _ leaseFileNames: [String],
    in directory: URL,
    matchingDigest signingDigest: Data?,
    now: Date
  ) -> ActiveLeaseSnapshot {
    var activeLeaseIDs: Set<UUID> = []
    var hasIncompleteInspection = false
    var matchingLeases: [WebEidFreshPinLease] = []
    var matchedRevokedLease = false
    for name in leaseFileNames {
      let url = directory.appendingPathComponent(name, isDirectory: false)
      guard
        let expectedID = Self.leaseID(fromLeaseFileName: name),
        let lease = Self.decodeLease(at: url),
        lease.leaseID == expectedID
      else {
        hasIncompleteInspection = true
        continue
      }
      if lease.isRevoked {
        if let signingDigest, lease.matches(signingDigest: signingDigest) {
          matchedRevokedLease = true
        }
        continue
      }
      guard lease.expiresAt > now else { continue }
      activeLeaseIDs.insert(lease.leaseID)
      if let signingDigest, lease.matches(signingDigest: signingDigest) {
        matchingLeases.append(lease)
      }
    }
    let matchedLease =
      (!hasIncompleteInspection && !matchedRevokedLease && matchingLeases.count == 1)
      ? matchingLeases.first
      : nil
    return ActiveLeaseSnapshot(
      activeLeaseIDs: activeLeaseIDs,
      hasIncompleteInspection: hasIncompleteInspection,
      hasActiveLease: !activeLeaseIDs.isEmpty,
      matchedLease: matchedLease,
      matchedRevokedLease: matchedRevokedLease
    )
  }

  /// Exclusively persists a new unexpired lease (`EEXIST` refuses overwrites).
  @discardableResult
  public func writeLease(_ lease: WebEidFreshPinLease, now: Date = Date()) -> Bool {
    guard
      !lease.isRevoked,
      lease.expiresAt > now,
      let directory = directoryProvider(),
      Self.ensurePrivateDirectory(directory)
    else {
      return false
    }
    Self.sweepStaleFiles(in: directory, now: now)
    guard let encoded = try? JSONEncoder().encode(lease) else { return false }
    let target = Self.leaseFileURL(in: directory, leaseID: lease.leaseID)
    return Self.writePrivateExclusive(encoded, to: target)
  }

  /// Atomically marks an existing lease file as revoked so in-flight token
  /// callbacks cancel instead of mistaking the vanished file for ordinary mTLS.
  @discardableResult
  public func revokeLease(leaseID: UUID) -> Bool {
    guard let directory = directoryProvider() else { return false }
    let target = Self.leaseFileURL(in: directory, leaseID: leaseID)
    guard let current = Self.decodeLease(at: target), current.leaseID == leaseID else {
      return false
    }
    guard let encoded = try? JSONEncoder().encode(current.revoked()) else { return false }
    return Self.writePrivateReplacing(encoded, to: target)
  }

  /// Removes only this ceremony's immutable lease file after worker completion.
  public func removeLease(leaseID: UUID) {
    guard let directory = directoryProvider() else { return }
    unlink(Self.leaseFileURL(in: directory, leaseID: leaseID).path)
  }

  /// Scans all per-ceremony lease files without unlinking any file.
  public func inspectLeases(
    matchingDigest signingDigest: Data? = nil,
    now: Date = Date()
  ) -> ActiveLeaseSnapshot {
    guard let directory = directoryProvider() else {
      return .failClosed
    }
    let names: [String]
    do {
      names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    } catch let error as NSError
      where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
    {
      return .empty
    } catch {
      return .failClosed
    }
    return Self.evaluateLeaseFiles(
      names.filter(Self.isLeaseFileName),
      in: directory,
      matchingDigest: signingDigest,
      now: now
    )
  }

  /// Whether the lease file for `leaseID` is present, non-revoked, unexpired, and digest-matched.
  public func isLeaseActive(
    leaseID: UUID,
    matchingDigest signingDigest: Data,
    now: Date = Date()
  ) -> Bool {
    guard let directory = directoryProvider() else { return false }
    let target = Self.leaseFileURL(in: directory, leaseID: leaseID)
    guard let lease = Self.decodeLease(at: target) else { return false }
    return lease.leaseID == leaseID
      && !lease.isRevoked
      && lease.expiresAt > now
      && lease.matches(signingDigest: signingDigest)
  }

  /// Exclusively writes the token extension's positive fresh-PIN receipt.
  @discardableResult
  public func writeReceipt(_ receipt: WebEidFreshPinReceipt) -> Bool {
    guard
      let directory = directoryProvider(),
      Self.ensurePrivateDirectory(directory)
    else {
      return false
    }
    guard let encoded = try? JSONEncoder().encode(receipt) else { return false }
    let target = Self.receiptFileURL(in: directory, leaseID: receipt.leaseID)
    return Self.writePrivateExclusive(encoded, to: target)
  }

  /// Atomically claims and removes the single-use confirmation receipt for `leaseID`.
  public func takeReceipt(leaseID: UUID) -> WebEidFreshPinReceipt? {
    guard
      let directory = directoryProvider(),
      let data = Self.takePrivateData(at: Self.receiptFileURL(in: directory, leaseID: leaseID)),
      let receipt = Self.decodeReceipt(from: data),
      receipt.leaseID == leaseID
    else {
      return nil
    }
    return receipt
  }

  /// Removes any unconsumed confirmation receipt for `leaseID`.
  public func removeReceipt(leaseID: UUID) {
    guard let directory = directoryProvider() else { return }
    unlink(Self.receiptFileURL(in: directory, leaseID: leaseID).path)
  }
}
