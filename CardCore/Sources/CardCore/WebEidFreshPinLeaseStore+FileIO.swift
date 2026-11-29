// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Low-level POSIX file I/O (`0700` dir, `0600` `O_NOFOLLOW`, exclusive `link`
/// publication, atomic `rename`-based single-use claiming, and `EINTR`/short-read
/// loops) for ``WebEidFreshPinLeaseStore``.
extension WebEidFreshPinLeaseStore {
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

  internal static func readPrivateData(at url: URL) -> Data? {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var fileStat = stat()
    guard
      fstat(descriptor, &fileStat) == 0,
      (fileStat.st_mode & S_IFMT) == S_IFREG,
      fileStat.st_size > 0,
      fileStat.st_size <= Self.maxLeaseFileBytes
    else {
      return nil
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
        return nil
      }
      if count == 0 { break }
      guard collected.count + count <= Self.maxLeaseFileBytes else { return nil }
      collected.append(contentsOf: chunk.prefix(count))
    }
    return collected.isEmpty ? nil : collected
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
  /// `destination` (used exclusively for transitioning a live lease to revoked).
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
  /// most one concurrent consumer can decode it, then unlinks the claimed copy.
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
}
