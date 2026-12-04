// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import CardCore
  import Foundation
  import Testing

  @testable import RefineIDTestHost

  internal struct FirefoxWebEidHostTests {
    @Test
    internal func usesNativeEndianJSONFrameAndRecognizesCleanEndOfStream() throws {
      let pipe = Pipe()
      try FirefoxWebEidFrame.write(["command": "quit"], to: pipe.fileHandleForWriting)
      try pipe.fileHandleForWriting.close()

      let body = try #require(FirefoxWebEidFrame.read(from: pipe.fileHandleForReading))
      let request = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
      #expect(request == ["command": "quit"])
      #expect(try FirefoxWebEidFrame.read(from: pipe.fileHandleForReading) == nil)
    }

    @Test
    internal func presenceSurvivesBridgeSweepAndClearsWhenReleased() throws {
      let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let bridge = parent.appendingPathComponent(WebEidValues.bridgeDirectoryName)
      try FileManager.default.createDirectory(at: bridge, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: parent) }
      let store = WebEidBridgeStore(directory: bridge)

      let lease = try #require(WebEidAppPresence.claim(in: store))
      #expect(try WebEidAppPresence.coordinatorIsRunning(in: store))
      store.sweepStaleFiles(now: .distantFuture)
      #expect(try WebEidAppPresence.coordinatorIsRunning(in: store))
      try lease.close()
      #expect(try !WebEidAppPresence.coordinatorIsRunning(in: store))
    }

    @Test
    internal func rejectsTruncatedAndUnboundedFrames() throws {
      let largestFrameLength = UInt32.max
      let validBody = Data("{}".utf8)
      for (length, body) in [
        (UInt32(validBody.count), Data()),
        (largestFrameLength, validBody),
      ] {
        let pipe = Pipe()
        var nativeLength = length
        let header = withUnsafeBytes(of: &nativeLength) { Data($0) }
        try pipe.fileHandleForWriting.write(contentsOf: header + body)
        try pipe.fileHandleForWriting.close()
        #expect(throws: WebEidError.self) {
          try FirefoxWebEidFrame.read(from: pipe.fileHandleForReading)
        }
      }
    }
  }

#endif
