// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import CardCore
  import Darwin
  import Foundation
  import notify
  import Security
  import Synchronization

  /// Serves one Firefox Web eID native messaging connection.
  ///
  /// The browser exchanges length-prefixed JSON. Interactive requests go
  /// through the app's existing origin-bound consent ceremony.
  internal enum FirefoxWebEidHost {
    private final class ConnectionState: Sendable {
      let launchFailed = Mutex(false)
      let cancelled = Mutex(false)
    }

    private static let manifestName = "eu.webeid.json"
    private static let extensionIdentifier = "{e68418bc-f2b0-4459-a9ea-3e72b6751b07}"
    private static let manifestArgumentIndex = 1
    private static let extensionArgumentIndex = 2
    private static let firefoxRequirement =
      #"anchor apple generic and identifier "org.mozilla.firefox" and certificate leaf[subject.OU] = "43AQ936H96""#
    private static let responsePollMilliseconds: Int32 = 100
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
      guard let output = isolateProtocolOutput() else {
        #if DEBUG
          DevErrorLog.report("Firefox Web eID could not reserve its output stream", source: .app)
        #endif
        return
      }
      defer { try? output.close() }
      serveConnection(input: input, output: output)
    }

    @MainActor
    private static func serveConnection(input: FileHandle, output: FileHandle) {
      do {
        try FirefoxWebEidFrame.write(
          WebEidResponsePayload.status(version: WebEidValues.compatibleProtocolVersion)
            .toDictionary(),
          to: output
        )
        guard let body = try FirefoxWebEidFrame.read(from: input) else {
          #if DEBUG
            DevErrorLog.report("Firefox Web eID connection closed before a command", source: .app)
          #endif
          return
        }
        guard let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else { throw invalidFrame }
        let response = try respond(to: message, input: input)
        try FirefoxWebEidFrame.write(response, to: output)
      } catch let error as WebEidError {
        #if DEBUG
          DevErrorLog.report("Firefox Web eID failed: \(error.code.rawValue)", source: .app)
        #endif
        do {
          try FirefoxWebEidFrame.write(error.responseDictionary(), to: output)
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

    private static func isolateProtocolOutput() -> FileHandle? {
      let protocolDescriptor = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
      guard protocolDescriptor >= 0 else { return nil }
      guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
        close(protocolDescriptor)
        return nil
      }
      return FileHandle(fileDescriptor: protocolDescriptor, closeOnDealloc: true)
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
      let state = ConnectionState()
      let signals = cancellationSources(for: request, store: store, state: state)
      defer { signals.forEach { $0.cancel() } }
      guard store.writeRequest(request) else {
        throw WebEidError(code: .nativeFatal, message: "RefineID Web eID bridge is unavailable")
      }
      defer { store.removeRequest(nonce: request.nonce) }
      notify_post(WebEidValues.requestNotification)

      do {
        try launchContainingAppIfNeeded(store: store, state: state)
      } catch {
        cancel(request, store: store, state: state)
        throw WebEidError(code: .nativeFatal, message: "RefineID could not be opened")
      }
      return try awaitResponse(for: request, store: store, input: input, state: state)
    }

    private static func launchContainingAppIfNeeded(store: WebEidBridgeStore) throws -> LaunchResult
    {
      let launch = LaunchResult()
      guard try !WebEidAppPresence.coordinatorIsRunning(in: store) else { return launch }

      // Keep the host out of AppKit and Launch Services so it cannot be
      // mistaken for the GUI instance that owns the consent prompt.
      let launcher = Process()
      launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      launcher.arguments = [
        "-g", "-j", "-a", Bundle.main.bundleURL.path,
        "--args", WebEidValues.webEidLaunchArgument,
      ]
      launcher.standardInput = FileHandle.nullDevice
      launcher.standardOutput = FileHandle.nullDevice
      launcher.standardError = FileHandle.nullDevice
      launcher.terminationHandler = { process in
        if process.terminationStatus != EXIT_SUCCESS {
          state.launchFailed.withLock { $0 = true }
        }
      }
      try launcher.run()
    }

    private static func cancellationSources(
      for request: WebEidBridgeRequest,
      store: WebEidBridgeStore,
      state: ConnectionState
    ) -> [any DispatchSourceSignal] {
      [SIGTERM, SIGINT, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { cancel(request, store: store, state: state) }
        source.resume()
        return source
      }
    }

    @MainActor
    private static func awaitResponse(
      for request: WebEidBridgeRequest,
      store: WebEidBridgeStore,
      input: FileHandle,
      state: ConnectionState
    ) throws -> [String: Any] {
      var browser = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
      while Date() < request.expiresAt {
        let ready = poll(&browser, watchedDescriptorCount, responsePollMilliseconds)
        if ready < 0, errno == EINTR { continue }
        guard ready == 0, !state.cancelled.withLock({ $0 }) else {
          cancel(request, store: store, state: state)
          throw WebEidError(code: .userCancelled, message: "Firefox Web eID connection closed")
        }
        if let response = store.takeResponse(nonce: request.nonce) {
          if let error = response.error { throw error }
          return response.toExtensionDictionary()
        }
        if state.launchFailed.withLock({ $0 }) {
          cancel(request, store: store, state: state)
          throw WebEidError(code: .nativeFatal, message: "RefineID could not be opened")
        }
      }
      cancel(request, store: store, state: state)
      throw WebEidError(code: .userTimeout, message: "Firefox Web eID request timed out")
    }

    private static func cancel(
      _ request: WebEidBridgeRequest,
      store: WebEidBridgeStore,
      state: ConnectionState
    ) {
      state.cancelled.withLock { cancelled in
        guard !cancelled else { return }
        if !store.writeCancellation(nonce: request.nonce) {
          #if DEBUG
            DevErrorLog.report("Firefox Web eID could not record cancellation", source: .app)
          #endif
        }
        notify_post(WebEidValues.cancelNotification)
        cancelled = true
      }
    }
  }

#endif
