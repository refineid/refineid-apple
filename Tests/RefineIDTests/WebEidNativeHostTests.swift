// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import CardCore
  import Foundation
  import Testing

  @testable import RefineIDTestHost

  internal struct WebEidNativeHostTests {
    private static let executable = "RefineID"
    private static let firefoxManifest = "/browser/NativeMessagingHosts/eu.webeid.json"
    private static let firefoxAddon = "{e68418bc-f2b0-4459-a9ea-3e72b6751b07}"
    private static let chromeOrigin = "chrome-extension://ncibgoaomkmdpilpocfeponihegamlic/"

    @Test
    internal func recognizesEachOfficialAddOnLaunchShape() {
      #expect(
        WebEidNativeInvocation(arguments: [
          Self.executable, Self.firefoxManifest, Self.firefoxAddon,
        ])
          == .host(.firefox))
      #expect(
        WebEidNativeInvocation(arguments: [Self.executable, Self.chromeOrigin]) == .host(.chrome))
      #expect(WebEidNativeInvocation(arguments: [Self.executable]) == .application)
      #expect(
        WebEidNativeInvocation(arguments: [Self.executable, WebEidValues.webEidLaunchArgument])
          == .application)
    }

    @Test
    internal func rejectsUnrecognizedExtensionsWithoutOpeningTheApp() {
      let unrecognizedCallers = [
        [Self.firefoxManifest],
        [Self.firefoxManifest, Self.chromeOrigin],
        ["chrome-extension://another-extension/"],
        [Self.chromeOrigin + "unexpected"],
      ]
      for caller in unrecognizedCallers {
        #expect(
          WebEidNativeInvocation(arguments: [Self.executable] + caller) == .unrecognizedExtension)
      }
    }

    @Test
    internal func usesNativeEndianJSONFrameAndRecognizesCleanEndOfStream() throws {
      let pipe = Pipe()
      try WebEidNativeFrame.write(["command": "quit"], to: pipe.fileHandleForWriting)
      try pipe.fileHandleForWriting.close()

      let received = try WebEidNativeFrame.read(from: pipe.fileHandleForReading)
      let body = try #require(received)
      let object = try JSONSerialization.jsonObject(with: body)
      let request = try #require(object as? [String: String])
      #expect(request == ["command": "quit"])
      #expect(try WebEidNativeFrame.read(from: pipe.fileHandleForReading) == nil)
    }

    @Test
    internal func presenceSurvivesBridgeSweepAndClearsWhenReleased() throws {
      let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let bridge = parent.appendingPathComponent(WebEidValues.bridgeDirectoryName)
      try FileManager.default.createDirectory(at: bridge, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: parent) }
      let store = WebEidBridgeStore(directory: bridge)

      let claimed = try WebEidAppPresence.claim(in: store)
      let lease = try #require(claimed)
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
          try WebEidNativeFrame.read(from: pipe.fileHandleForReading)
        }
      }
    }
  }

#endif
