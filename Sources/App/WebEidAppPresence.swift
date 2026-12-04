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
      guard let directory = store.directory else { throw CocoaError(.fileNoSuchFile) }
      // Keep the kernel lease outside the bridge's stale-message sweep.
      let path = directory.deletingLastPathComponent().appendingPathComponent(filename)
      let descriptor = open(
        path.path,
        O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
        mode_t(WebEidValues.bridgeFilePermissions)
      )
      guard descriptor >= 0 else { throw POSIXError(.EIO) }
      if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      }
      let blocked = errno == EWOULDBLOCK
      close(descriptor)
      if blocked { return nil }
      throw POSIXError(.EIO)
    }

    internal static func coordinatorIsRunning(in store: WebEidBridgeStore) throws -> Bool {
      guard let probe = try claim(in: store) else { return true }
      try probe.close()
      return false
    }
  }

#endif
