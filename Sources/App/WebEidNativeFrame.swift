// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import CardCore
  import Foundation

  /// Reads and writes Web eID messages using the browser native messaging format.
  internal enum WebEidNativeFrame {
    // The Web eID native application caps the framed JSON request at 8 KiB.
    private static let maximumRequestBytes = 8_192
    // Native messaging uses an unsigned 32-bit length in native byte order.
    private static let lengthBytes = MemoryLayout<UInt32>.size

    private static let invalidFrame = WebEidError(
      code: .nativeInvalidArgument,
      message: "Invalid browser native message frame"
    )

    internal static func read(from handle: FileHandle) throws -> Data? {
      guard let prefix = try readExactly(lengthBytes, from: handle) else { return nil }
      let length = Int(prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
      guard length > 0, length <= maximumRequestBytes,
        let body = try readExactly(length, from: handle)
      else {
        throw invalidFrame
      }
      return body
    }

    internal static func write(_ message: [String: Any], to handle: FileHandle) throws {
      let body = try JSONSerialization.data(withJSONObject: message)
      var length = UInt32(body.count)
      var frame = withUnsafeBytes(of: &length) { Data($0) }
      frame.append(body)
      try handle.write(contentsOf: frame)
    }

    private static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data? {
      var data = Data()
      while data.count < count {
        guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
          if data.isEmpty { return nil }
          throw invalidFrame
        }
        data.append(chunk)
      }
      return data
    }

  }

#endif
