// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Low-level POSIX file I/O (`0700` dir, `0600` `O_NOFOLLOW`, errno-preserving
/// directory status, non-blocking bounded `flock`, exclusive `link` publication,
/// atomic `rename` replacement, and stale/temp file sweeping) for
/// ``WebEidFreshPinLeaseStore``.
extension WebEidFreshPinLeaseStore {
  internal enum DirectoryStatus {
    case exists
    case inaccessible
    case missing
  }

  internal enum ReadResult {
    case data(Data)
    case missing
    case unreadable
  }

  internal struct CancellationRecord: Codable {
    internal let expiresAt: Date
  }

  private static let lockRetryIntervalMicroseconds: useconds_t = 2_000
  private static let maxLockWaitAttempts = 125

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

  internal static func cancelFileURL(in directory: URL, cancellationKeyHash: Data) -> URL {
    let hex = cancellationKeyHash.map { byte in String(format: "%02x", byte) }.joined()
    return directory.appendingPathComponent(
      WebEidValues.freshPinCancelFilePrefix + hex + WebEidValues.freshPinFileSuffix,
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

  /// Errno-preserving POSIX directory check distinguishing genuine `ENOENT`
  /// absence from permission/I/O errors (which must fail closed).
  internal static func directoryStatus(at directory: URL) -> DirectoryStatus {
    var info = stat()
    if stat(directory.path, &info) == 0 {
      return (info.st_mode & S_IFMT) == S_IFDIR ? .exists : .inaccessible
    }
    return errno == ENOENT ? .missing : .inaccessible
  }

  internal static func ensurePrivateDirectory(_ directory: URL) -> Bool {
    switch Self.directoryStatus(at: directory) {
    case .exists:
      return chmod(directory.path, mode_t(WebEidValues.bridgeDirectoryPermissions)) == 0

    case .inaccessible:
      return false

    case .missing:
      do {
        try FileManager.default.createDirectory(
          at: directory,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: WebEidValues.bridgeDirectoryPermissions]
        )
        return true
      } catch {
        return false
      }
    }
  }

  /// Acquires a non-blocking bounded advisory `flock` on the never-unlinked
  /// store lock file in `directory`, avoiding indefinite stalls or background
  /// file-lock termination on iOS.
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
    let operation = (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
    var acquired = false
    for _ in 0..<Self.maxLockWaitAttempts {
      if flock(descriptor, operation) == 0 {
        acquired = true
        break
      }
      if errno == EINTR { continue }
      if errno == EWOULDBLOCK {
        usleep(Self.lockRetryIntervalMicroseconds)
        continue
      }
      return nil
    }
    guard acquired else { return nil }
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

  internal static func writePrivateExclusive(_ data: Data, to destination: URL) -> Bool {
    guard let tempURL = Self.writePrivateTempFile(data, in: destination.deletingLastPathComponent())
    else {
      return false
    }
    defer { unlink(tempURL.path) }
    return link(tempURL.path, destination.path) == 0
  }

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

  internal static func sweepStaleFiles(in directory: URL, now: Date) {
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
      return
    }
    let maxSweepAge = max(
      WebEidValues.staleBridgeFileAgeSeconds,
      WebEidValues.maximumBridgeTimeoutSeconds + WebEidValues.responseDeliveryGraceSeconds
    )
    let cutoff = now.addingTimeInterval(-maxSweepAge)
    for name in entries where Self.isSweepableFileName(name) {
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

  /// Read-only check for an unexpired cross-process cancellation tombstone
  /// (safe under both shared and exclusive locks; expired files are swept under `LOCK_EX`).
  internal static func hasActiveCancellationLocked(
    in directory: URL,
    cancellationKeyHash: Data,
    now: Date
  ) -> Bool {
    let url = Self.cancelFileURL(in: directory, cancellationKeyHash: cancellationKeyHash)
    switch Self.readPrivateFile(at: url) {
    case .missing:
      return false

    case .unreadable:
      return true

    case .data(let bytes):
      guard let record = try? JSONDecoder().decode(CancellationRecord.self, from: bytes) else {
        return true
      }
      return record.expiresAt > now
    }
  }

  internal static func isLeaseCancelledLocked(
    _ lease: WebEidFreshPinLease,
    in directory: URL,
    now: Date
  ) -> Bool {
    guard
      let cancelHash = lease.cancellationKeyHash,
      cancelHash.count == WebEidValues.freshPinDigestByteCount
    else {
      return false
    }
    return Self.hasActiveCancellationLocked(
      in: directory,
      cancellationKeyHash: cancelHash,
      now: now
    )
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
      if lease.state != .active
        || lease.expiresAt <= now
        || Self.isLeaseCancelledLocked(lease, in: directory, now: now)
      {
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

  private static func isSweepableFileName(_ name: String) -> Bool {
    if name.hasPrefix("."), name.hasSuffix(".tmp") || name.hasSuffix(".claimed") {
      return true
    }
    guard name.hasSuffix(WebEidValues.freshPinFileSuffix) else { return false }
    return name.hasPrefix(WebEidValues.freshPinLeaseFilePrefix)
      || name.hasPrefix(WebEidValues.freshPinReceiptFilePrefix)
      || name.hasPrefix(WebEidValues.freshPinCancelFilePrefix)
  }
}
