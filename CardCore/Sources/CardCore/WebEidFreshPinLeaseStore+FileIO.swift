// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Low-level POSIX file I/O (`0700` dir, `0600` `O_NOFOLLOW`, `flock`
/// cross-process serialization, exclusive `link` publication, atomic
/// `rename`-based claiming, and `EINTR`/short-read loops) for
/// ``WebEidFreshPinLeaseStore``.
extension WebEidFreshPinLeaseStore {
  internal enum ReadResult {
    case missing
    case unreadable
    case data(Data)
  }

  internal static func leaseFileURL(in directory: URL, leaseID: UUID) -> URL {
    directory.appendingPathComponent(
      WebEidValues.freshPinLeaseFilePrefix + leaseID.uuidString + WebEidValues.freshPinFileSuffix,
      isDirectory: false
    )
  }

  internal static func receiptFileURL(in directory: URL, leaseID: UUID) -> URL {
    directory.appendingPathComponent(
      WebEidValues.freshPinReceiptFilePrefix
        + leaseID.uuidString
        + WebEidValues.freshPinFileSuffix,
      isDirectory: false
    )
  }

  internal static func isLeaseFileName(_ name: String) -> Bool {
    name.hasPrefix(WebEidValues.freshPinLeaseFilePrefix)
      && name.hasSuffix(WebEidValues.freshPinFileSuffix)
  }

  internal static func leaseID(fromLeaseFileName name: String) -> UUID? {
    guard Self.isLeaseFileName(name) else { return nil }
    let trimmed = name.dropFirst(WebEidValues.freshPinLeaseFilePrefix.count)
      .dropLast(WebEidValues.freshPinFileSuffix.count)
    return UUID(uuidString: String(trimmed))
  }

  internal static func ensurePrivateDirectory(_ directory: URL) -> Bool {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    if manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
      guard isDirectory.boolValue else { return false }
      return chmod(directory.path, mode_t(WebEidValues.bridgeDirectoryPermissions)) == 0
    }
    do {
      try manager.createDirectory(
        at: directory,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: WebEidValues.bridgeDirectoryPermissions]
      )
      return true
    } catch {
      return false
    }
  }

  /// Acquires an advisory `flock` on the never-unlinked store lock file in
  /// `directory`, serializing lease revocation, receipt publication, single-use
  /// receipt consumption, and cleanup across extension processes.
  internal static func withStoreLock<Result>(
    in directory: URL,
    exclusive: Bool,
    body: () -> Result
  ) -> Result? {
    let lockURL = directory.appendingPathComponent(
      WebEidValues.freshPinLockFileName,
      isDirectory: false
    )
    let descriptor = open(
      lockURL.path,
      O_RDWR | O_CREAT | O_NOFOLLOW,
      mode_t(WebEidValues.bridgeFilePermissions)
    )
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var fileStat = stat()
    guard fstat(descriptor, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG else {
      return nil
    }
    let operation = exclusive ? LOCK_EX : LOCK_SH
    while flock(descriptor, operation) != 0 {
      if errno == EINTR { continue }
      return nil
    }
    defer { _ = flock(descriptor, LOCK_UN) }
    return body()
  }

  internal static func readPrivateFile(at url: URL) -> ReadResult {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
    if descriptor < 0 {
      return errno == ENOENT ? .missing : .unreadable
    }
    defer { close(descriptor) }
    var fileStat = stat()
    guard
      fstat(descriptor, &fileStat) == 0,
      (fileStat.st_mode & S_IFMT) == S_IFREG,
      fileStat.st_size > 0,
      fileStat.st_size <= Self.maxLeaseFileBytes
    else {
      return .unreadable
    }
    var collected = Data()
    collected.reserveCapacity(Int(fileStat.st_size))
    var chunk = [UInt8](repeating: 0, count: Self.readBufferBytes)
    while true {
      let count = chunk.withUnsafeMutableBytes { raw -> Int in
        guard let base = raw.baseAddress else { return -1 }
        return read(descriptor, base, raw.count)
      }
      if count < 0 {
        if errno == EINTR { continue }
        return .unreadable
      }
      if count == 0 { break }
      guard collected.count + count <= Self.maxLeaseFileBytes else { return .unreadable }
      collected.append(contentsOf: chunk.prefix(count))
    }
    return collected.isEmpty ? .unreadable : .data(collected)
  }

  internal static func readPrivateData(at url: URL) -> Data? {
    if case .data(let bytes) = Self.readPrivateFile(at: url) {
      return bytes
    }
    return nil
  }

  /// Writes `data` to a private `0600` temp file and publishes it atomically
  /// without replacing an existing destination (`link` fails with `EEXIST`).
  internal static func writePrivateExclusive(_ data: Data, to destination: URL) -> Bool {
    guard let tempURL = Self.writePrivateTempFile(data, in: destination.deletingLastPathComponent())
    else {
      return false
    }
    defer { unlink(tempURL.path) }
    return link(tempURL.path, destination.path) == 0
  }

  /// Writes `data` to a private `0600` temp file and atomically replaces
  /// `destination` under the store lock.
  internal static func writePrivateReplacing(_ data: Data, to destination: URL) -> Bool {
    guard let tempURL = Self.writePrivateTempFile(data, in: destination.deletingLastPathComponent())
    else {
      return false
    }
    guard rename(tempURL.path, destination.path) == 0 else {
      unlink(tempURL.path)
      return false
    }
    return true
  }

  /// Atomically claims `source` by renaming it to a unique private path so at
  /// most one consumer can decode it, then unlinks the claimed copy.
  internal static func takePrivateData(at source: URL) -> Data? {
    let claimed = source.deletingLastPathComponent()
      .appendingPathComponent(".\(UUID().uuidString).claimed", isDirectory: false)
    guard rename(source.path, claimed.path) == 0 else { return nil }
    defer { unlink(claimed.path) }
    return Self.readPrivateData(at: claimed)
  }

  internal static func sweepStaleFiles(in directory: URL, now: Date) {
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
      return
    }
    let maxSweepAge = max(
      WebEidValues.staleBridgeFileAgeSeconds,
      WebEidValues.maximumBridgeTimeoutSeconds + WebEidValues.responseDeliveryGraceSeconds
    )
    let cutoff = now.addingTimeInterval(-maxSweepAge)
    for name in entries where Self.isFreshPinFileName(name) {
      let url = directory.appendingPathComponent(name, isDirectory: false)
      guard
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
        let modified = attrs[.modificationDate] as? Date,
        modified < cutoff
      else {
        continue
      }
      unlink(url.path)
    }
  }

  internal static func decodeLease(at url: URL) -> WebEidFreshPinLease? {
    guard let data = Self.readPrivateData(at: url) else { return nil }
    return try? JSONDecoder().decode(WebEidFreshPinLease.self, from: data)
  }

  internal static func decodeReceipt(from data: Data) -> WebEidFreshPinReceipt? {
    try? JSONDecoder().decode(WebEidFreshPinReceipt.self, from: data)
  }

  internal static func evaluateLeaseFiles(
    _ leaseFileNames: [String],
    in directory: URL,
    matchingDigest signingDigest: Data?,
    now: Date
  ) -> ActiveLeaseSnapshot {
    var activeLeaseExpiries: [UUID: Date] = [:]
    var terminatedLeaseIDs: Set<UUID> = []
    var hasIncompleteInspection = false
    var matchingLeases: [WebEidFreshPinLease] = []
    var matchedTerminatedLease = false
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
      if lease.state != .active || lease.expiresAt <= now {
        terminatedLeaseIDs.insert(lease.leaseID)
        if let signingDigest, lease.matches(signingDigest: signingDigest) {
          matchedTerminatedLease = true
        }
        continue
      }
      activeLeaseExpiries[lease.leaseID] = lease.expiresAt
      if let signingDigest, lease.matches(signingDigest: signingDigest) {
        matchingLeases.append(lease)
      }
    }
    let matchedLease =
      (!hasIncompleteInspection && !matchedTerminatedLease && matchingLeases.count == 1)
      ? matchingLeases.first
      : nil
    return ActiveLeaseSnapshot(
      activeLeaseExpiries: activeLeaseExpiries,
      terminatedLeaseIDs: terminatedLeaseIDs,
      hasIncompleteInspection: hasIncompleteInspection,
      matchedLease: matchedLease,
      matchedTerminatedLease: matchedTerminatedLease
    )
  }

  private static func writePrivateTempFile(_ data: Data, in directory: URL) -> URL? {
    let tempURL = directory.appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
    let descriptor = open(
      tempURL.path,
      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
      mode_t(WebEidValues.bridgeFilePermissions)
    )
    guard descriptor >= 0 else { return nil }
    let written = data.withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return false }
      var offset = 0
      while offset < raw.count {
        let count = write(descriptor, base.advanced(by: offset), raw.count - offset)
        if count < 0 {
          if errno == EINTR { continue }
          return false
        }
        if count == 0 { return false }
        offset += count
      }
      return true
    }
    let closed = close(descriptor) == 0
    guard written, closed else {
      unlink(tempURL.path)
      return nil
    }
    return tempURL
  }

  private static func isFreshPinFileName(_ name: String) -> Bool {
    guard name.hasSuffix(WebEidValues.freshPinFileSuffix) else { return false }
    return name.hasPrefix(WebEidValues.freshPinLeaseFilePrefix)
      || name.hasPrefix(WebEidValues.freshPinReceiptFilePrefix)
  }

  /// Revokes every active lease matching `cancellationKeyHash` (cross-process
  /// cancellation fallback when a second extension process receives `cancel`).
  @discardableResult
  public func revokeMatchingLeases(cancellationKeyHash: Data) -> Int {
    guard
      cancellationKeyHash.count == WebEidValues.freshPinDigestByteCount,
      let directory = resolvedDirectory()
    else {
      return 0
    }
    var isDir: ObjCBool = false
    guard
      FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir),
      isDir.boolValue
    else {
      return 0
    }
    return Self.withStoreLock(in: directory, exclusive: true) {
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
    } ?? 0
  }

  /// Whether the lease file for `leaseID` is present, active, unexpired, and digest-matched.
  public func isLeaseActive(
    leaseID: UUID,
    matchingDigest signingDigest: Data,
    now: Date = Date()
  ) -> Bool {
    guard let directory = resolvedDirectory() else { return false }
    var isDir: ObjCBool = false
    guard
      FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir),
      isDir.boolValue
    else {
      return false
    }
    return Self.withStoreLock(in: directory, exclusive: false) {
      let target = Self.leaseFileURL(in: directory, leaseID: leaseID)
      guard let lease = Self.decodeLease(at: target) else { return false }
      return lease.leaseID == leaseID
        && lease.state == .active
        && lease.expiresAt > now
        && lease.matches(signingDigest: signingDigest)
    } ?? false
  }
}
