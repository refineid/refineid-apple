// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import AppKit
  import CardCore
  import Darwin
  import Foundation
  import notify
  import Security

  /// Serves one Firefox Web eID native messaging connection.
  ///
  /// The browser exchanges length-prefixed JSON. Interactive requests go
  /// through the app's existing origin-bound consent ceremony.
  internal enum FirefoxWebEidHost {
    private static let manifestName = "eu.webeid.json"
    private static let extensionIdentifier = "{e68418bc-f2b0-4459-a9ea-3e72b6751b07}"
    private static let manifestArgumentIndex = 1
    private static let extensionArgumentIndex = 2
    private static let firefoxRequirement =
      #"anchor apple generic and identifier "org.mozilla.firefox" and certificate leaf[subject.OU] = "43AQ936H96""#
    // The Web eID native application caps the framed JSON request at 8 KiB.
    private static let maximumRequestBytes = 8_192
    private static let responsePollMilliseconds: Int32 = 100
    // Firefox uses an unsigned 32-bit length in native byte order.
    private static let lengthBytes = MemoryLayout<UInt32>.size
    private static let watchedDescriptorCount: nfds_t = 1

    private static let invalidFrame = WebEidError(
      code: .nativeInvalidArgument,
      message: "Invalid Firefox native message frame"
    )

    internal static func isNativeInvocation(_ arguments: [String]) -> Bool {
      guard arguments.indices.contains(manifestArgumentIndex) else { return false }
      return URL(fileURLWithPath: arguments[manifestArgumentIndex]).lastPathComponent
        == manifestName
    }

    @MainActor
    internal static func run(arguments: [String]) {
      guard arguments.indices.contains(extensionArgumentIndex),
        arguments[extensionArgumentIndex] == extensionIdentifier
      else {
        #if DEBUG
          DevErrorLog.report("Firefox Web eID refused an unrecognized add-on", source: .app)
        #endif
        return
      }
      guard isFirefoxParent() else {
        #if DEBUG
          DevErrorLog.report(
            "Firefox Web eID refused a parent other than signed Firefox", source: .app)
        #endif
        return
      }
      signal(SIGPIPE, SIG_IGN)
      let input = FileHandle.standardInput
      let output = FileHandle.standardOutput
      do {
        try writeFrame(
          WebEidResponsePayload.status(version: WebEidValues.compatibleProtocolVersion)
            .toDictionary(),
          to: output
        )
        guard let body = try readFrame(from: input) else {
          #if DEBUG
            DevErrorLog.report("Firefox Web eID connection closed before a command", source: .app)
          #endif
          return
        }
        guard let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else { throw invalidFrame }
        let response = try respond(to: message, input: input)
        try writeFrame(response, to: output)
      } catch let error as WebEidError {
        #if DEBUG
          DevErrorLog.report("Firefox Web eID failed: \(error.code.rawValue)", source: .app)
        #endif
        do {
          try writeFrame(error.responseDictionary(), to: output)
        } catch {
          #if DEBUG
            DevErrorLog.report("Firefox Web eID could not write an error reply", source: .app)
          #endif
        }
      } catch {
        #if DEBUG
          DevErrorLog.report("Firefox Web eID stream I/O failed", source: .app)
        #endif
      }
    }

    private static func isFirefoxParent() -> Bool {
      let parent = getppid()
      let attributes = [kSecGuestAttributePid as String: parent] as CFDictionary
      var process: SecCode?
      var requirement: SecRequirement?
      guard
        SecCodeCopyGuestWithAttributes(nil, attributes, [], &process) == errSecSuccess,
        let process,
        SecRequirementCreateWithString(firefoxRequirement as CFString, [], &requirement)
          == errSecSuccess,
        let requirement
      else { return false }
      return SecCodeCheckValidity(process, [], requirement) == errSecSuccess && getppid() == parent
    }

    internal static func readFrame(from handle: FileHandle) throws -> Data? {
      guard let prefix = try readExactly(lengthBytes, from: handle) else { return nil }
      let length = Int(prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
      guard length > 0, length <= maximumRequestBytes,
        let body = try readExactly(length, from: handle)
      else {
        throw invalidFrame
      }
      return body
    }

    internal static func writeFrame(_ message: [String: Any], to handle: FileHandle) throws {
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

    @MainActor
    private static func respond(to message: [String: Any], input: FileHandle) throws -> [String:
      Any]
    {
      // The official add-on uses this exchange after checking the version.
      if message["command"] as? String == "quit" { return [:] }
      let command = try WebEidCommand.parse(dictionary: message)
      guard case .authenticate = command else {
        throw WebEidError(
          code: .nativeInvalidArgument,
          message: "Firefox Web eID supports authentication"
        )
      }

      let store = WebEidBridgeStore.shared
      let now = Date()
      let request = WebEidBridgeRequest(
        nonce: UUID(),
        createdAt: now,
        expiresAt: now.addingTimeInterval(WebEidValues.defaultUserInteractionTimeoutSeconds),
        command: command
      )
      guard store.writeRequest(request) else {
        throw WebEidError(code: .nativeFatal, message: "RefineID Web eID bridge is unavailable")
      }
      defer { store.removeRequest(nonce: request.nonce) }
      notify_post(WebEidValues.requestNotification)
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = false
      configuration.arguments = [WebEidValues.webEidLaunchArgument]
      NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) {
        _, error in
        if error != nil {
          #if DEBUG
            DevErrorLog.report("Firefox Web eID could not launch RefineID", source: .app)
          #endif
          store.writeResponse(
            WebEidBridgeResponse(
              nonce: request.nonce,
              error: WebEidError(code: .nativeFatal, message: "RefineID could not be opened")
            )
          )
        }
      }

      return try awaitResponse(for: request, store: store, input: input)
    }

    private static func awaitResponse(
      for request: WebEidBridgeRequest, store: WebEidBridgeStore, input: FileHandle
    ) throws -> [String: Any] {
      var browser = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
      while Date() < request.expiresAt {
        let ready = poll(&browser, watchedDescriptorCount, responsePollMilliseconds)
        if ready < 0, errno == EINTR { continue }
        guard ready == 0 else {
          cancel(request, store: store)
          throw WebEidError(code: .userCancelled, message: "Firefox Web eID connection closed")
        }
        if let response = store.takeResponse(nonce: request.nonce) {
          if let error = response.error { throw error }
          return response.toExtensionDictionary()
        }
      }
      cancel(request, store: store)
      throw WebEidError(code: .userTimeout, message: "Firefox Web eID request timed out")
    }

    private static func cancel(_ request: WebEidBridgeRequest, store: WebEidBridgeStore) {
      if !store.writeCancellation(nonce: request.nonce) {
        #if DEBUG
          DevErrorLog.report("Firefox Web eID could not record cancellation", source: .app)
        #endif
      }
      notify_post(WebEidValues.cancelNotification)
    }
  }

#endif
