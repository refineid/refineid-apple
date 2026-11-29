// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Synchronous, sandbox-authenticated App Group store for
/// ``WebEidFreshPinLease`` records (`0700` directory, `0600` `O_NOFOLLOW`
/// atomic temp-file + `rename`).
public final class WebEidFreshPinLeaseStore: Sendable {
  /// Shared production store backed by `group.fi.refineid.RefineID`.
  public static let shared = WebEidFreshPinLeaseStore(
    directoryProvider: WebEidFreshPinLeaseStore.defaultDirectory
  )

  private static let maxLeaseFileBytes = 4_096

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

  private static func ensurePrivateDirectory(_ directory: URL) -> Bool {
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

  private static func readPrivateData(at url: URL) -> Data? {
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
    var buffer = Data(count: Int(fileStat.st_size))
    let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
      guard let base = raw.baseAddress else { return -1 }
      return read(descriptor, base, raw.count)
    }
    guard readCount == Int(fileStat.st_size) else { return nil }
    return buffer
  }

  private static func writePrivateAtomic(_ data: Data, to destination: URL) -> Bool {
    let tempURL = destination.deletingLastPathComponent()
      .appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
    let descriptor = open(
      tempURL.path,
      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
      mode_t(WebEidValues.bridgeFilePermissions)
    )
    guard descriptor >= 0 else { return false }
    let written = data.withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return false }
      var offset = 0
      while offset < raw.count {
        let count = write(descriptor, base.advanced(by: offset), raw.count - offset)
        if count <= 0 { return false }
        offset += count
      }
      return true
    }
    let synced = written && fsync(descriptor) == 0
    let closed = close(descriptor) == 0
    guard synced, closed else {
      unlink(tempURL.path)
      return false
    }
    guard rename(tempURL.path, destination.path) == 0 else {
      unlink(tempURL.path)
      return false
    }
    return true
  }

  private static func decodeLease(at url: URL) -> WebEidFreshPinLease? {
    guard let data = Self.readPrivateData(at: url) else { return nil }
    return try? JSONDecoder().decode(WebEidFreshPinLease.self, from: data)
  }

  /// Atomically persists `lease` synchronously before `SecKeyCreateSignature`.
  @discardableResult
  public func writeLease(_ lease: WebEidFreshPinLease) -> Bool {
    guard
      let directory = directoryProvider(),
      Self.ensurePrivateDirectory(directory)
    else {
      return false
    }
    guard let encoded = try? JSONEncoder().encode(lease) else { return false }
    let target = directory.appendingPathComponent(
      WebEidValues.freshPinLeaseFileName,
      isDirectory: false
    )
    return Self.writePrivateAtomic(encoded, to: target)
  }

  /// Removes the persisted lease only when it still matches `leaseID`.
  public func removeLease(leaseID: UUID) {
    guard let directory = directoryProvider() else { return }
    let target = directory.appendingPathComponent(
      WebEidValues.freshPinLeaseFileName,
      isDirectory: false
    )
    guard let current = Self.decodeLease(at: target), current.leaseID == leaseID else {
      return
    }
    unlink(target.path)
  }

  /// Returns the currently live lease, deleting any expired lease file.
  public func activeLease(now: Date = Date()) -> WebEidFreshPinLease? {
    guard let directory = directoryProvider() else { return nil }
    let target = directory.appendingPathComponent(
      WebEidValues.freshPinLeaseFileName,
      isDirectory: false
    )
    guard let lease = Self.decodeLease(at: target) else { return nil }
    guard lease.expiresAt > now else {
      unlink(target.path)
      return nil
    }
    return lease
  }

  /// Returns the live lease when its SHA-256 digest binding matches `signingDigest`.
  public func activeLease(matchingDigest signingDigest: Data, now: Date = Date())
    -> WebEidFreshPinLease?
  {
    guard let lease = activeLease(now: now), lease.matches(signingDigest: signingDigest) else {
      return nil
    }
    return lease
  }
}
