// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import CardCore
  import Darwin
  import Foundation

  /// The GUI coordinator holds a local lease while it can receive browser requests.
  internal enum WebEidAppPresence {
    private static let filename = ".macos-coordinator.lock"

    internal static func claim(in store: WebEidBridgeStore) throws -> FileHandle? {
      let descriptor = try openLease(in: store)
      var lock = wholeFileWriteLock()
      if fcntl(descriptor, F_OFD_SETLK, &lock) == 0 {
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      }
      let blocked = errno == EAGAIN || errno == EACCES
      close(descriptor)
      if blocked { return nil }
      throw POSIXError(.EIO)
    }

    internal static func coordinatorIsRunning(in store: WebEidBridgeStore) throws -> Bool {
      let descriptor = try openLease(in: store)
      defer { close(descriptor) }
      // Query an existing lease without taking a lock that could look like
      // the coordinator or prevent it from claiming its own lease.
      var lock = wholeFileWriteLock()
      guard fcntl(descriptor, F_OFD_GETLK, &lock) == 0 else { throw POSIXError(.EIO) }
      return lock.l_type != F_UNLCK
    }

    private static func wholeFileWriteLock() -> flock {
      var lock = flock()
      lock.l_type = Int16(F_WRLCK)
      lock.l_whence = Int16(SEEK_SET)
      return lock
    }

    private static func openLease(in store: WebEidBridgeStore) throws -> Int32 {
      guard let directory = store.directory else { throw CocoaError(.fileNoSuchFile) }
      // Keep the kernel lease outside the bridge's stale-message sweep.
      let path = directory.deletingLastPathComponent().appendingPathComponent(filename)
      let descriptor = open(
        path.path,
        O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
        mode_t(WebEidValues.bridgeFilePermissions)
      )
      guard descriptor >= 0 else { throw POSIXError(.EIO) }
      return descriptor
    }
  }

#endif
