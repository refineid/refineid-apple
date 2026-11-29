// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Synchronous, sandbox-authenticated App Group store for immutable
/// per-ceremony ``WebEidFreshPinLease`` and ``WebEidFreshPinReceipt`` files
/// (`0700` directory, `0600` `O_NOFOLLOW` atomic temp-file + `fsync` + `rename`).
///
/// Each ceremony owns its own immutable filename so cleanup can never unlink a
/// newer ceremony's lease, and token-side readers never unlink lease files.
public final class WebEidFreshPinLeaseStore: Sendable {
  /// Result of scanning active Web eID fresh-PIN lease files.
  public struct ActiveLeaseSnapshot: Equatable, Sendable {
    /// Empty snapshot when no lease files exist.
    public static let empty = Self(
      activeLeaseIDs: [],
      hasUnreadableOrActiveLease: false,
      matchedLease: nil
    )

    /// Fail-closed snapshot when the lease directory cannot be read.
    public static let failClosed = Self(
      activeLeaseIDs: [],
      hasUnreadableOrActiveLease: true,
      matchedLease: nil
    )

    /// Identifiers of all currently unexpired, valid leases on disk.
    public let activeLeaseIDs: Set<UUID>

    /// True when any unexpired lease exists, when any lease file is corrupt or
    /// unreadable, or when the App Group directory cannot be inspected (fail closed).
    public let hasUnreadableOrActiveLease: Bool

    /// The single unexpired lease matching the requested signing digest, or `nil`
    /// when none (or more than one ambiguous lease) matches.
    public let matchedLease: WebEidFreshPinLease?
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
    var hasUnreadableOrActiveLease = false
    var matchingLeases: [WebEidFreshPinLease] = []
    for name in leaseFileNames {
      let url = directory.appendingPathComponent(name, isDirectory: false)
      guard let lease = Self.decodeLease(at: url) else {
        hasUnreadableOrActiveLease = true
        continue
      }
      guard lease.expiresAt > now else { continue }
      activeLeaseIDs.insert(lease.leaseID)
      hasUnreadableOrActiveLease = true
      if let signingDigest, lease.matches(signingDigest: signingDigest) {
        matchingLeases.append(lease)
      }
    }
    let matchedLease = matchingLeases.count == 1 ? matchingLeases.first : nil
    return ActiveLeaseSnapshot(
      activeLeaseIDs: activeLeaseIDs,
      hasUnreadableOrActiveLease: hasUnreadableOrActiveLease,
      matchedLease: matchedLease
    )
  }

  /// Atomically persists an immutable per-ceremony lease before `SecKeyCreateSignature`.
  @discardableResult
  public func writeLease(_ lease: WebEidFreshPinLease, now: Date = Date()) -> Bool {
    guard
      let directory = directoryProvider(),
      Self.ensurePrivateDirectory(directory)
    else {
      return false
    }
    Self.sweepStaleFiles(in: directory, now: now)
    guard let encoded = try? JSONEncoder().encode(lease) else { return false }
    let target = Self.leaseFileURL(in: directory, leaseID: lease.leaseID)
    return Self.writePrivateAtomic(encoded, to: target)
  }

  /// Removes only this ceremony's immutable lease file (never touching other leases).
  public func removeLease(leaseID: UUID) {
    guard let directory = directoryProvider() else { return }
    unlink(Self.leaseFileURL(in: directory, leaseID: leaseID).path)
  }

  /// Scans all per-ceremony lease files without unlinking any file.
  ///
  /// Fails closed (`hasUnreadableOrActiveLease == true`) whenever any unexpired
  /// lease exists, any lease file is unreadable or corrupt, or the App Group
  /// directory cannot be read.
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

  /// Whether the lease file for `leaseID` is present, unexpired, and digest-matched.
  public func isLeaseActive(
    leaseID: UUID,
    matchingDigest signingDigest: Data,
    now: Date = Date()
  ) -> Bool {
    guard let directory = directoryProvider() else { return false }
    let target = Self.leaseFileURL(in: directory, leaseID: leaseID)
    guard let lease = Self.decodeLease(at: target) else { return false }
    return lease.leaseID == leaseID
      && lease.expiresAt > now
      && lease.matches(signingDigest: signingDigest)
  }

  /// Atomically writes the token extension's positive fresh-PIN confirmation receipt.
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
    return Self.writePrivateAtomic(encoded, to: target)
  }

  /// Reads and unlinks the single-use confirmation receipt for `leaseID`.
  public func takeReceipt(leaseID: UUID) -> WebEidFreshPinReceipt? {
    guard let directory = directoryProvider() else { return nil }
    let target = Self.receiptFileURL(in: directory, leaseID: leaseID)
    let receipt = Self.decodeReceipt(at: target)
    unlink(target.path)
    return receipt
  }

  /// Removes any unconsumed confirmation receipt for `leaseID`.
  public func removeReceipt(leaseID: UUID) {
    guard let directory = directoryProvider() else { return }
    unlink(Self.receiptFileURL(in: directory, leaseID: leaseID).path)
  }
}
