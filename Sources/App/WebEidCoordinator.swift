// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(macOS)

  import CardCore
  import Foundation
  import notify

  /// Receives requests written by the Web eID browser entry points into the
  /// shared App Group bridge, runs one interactive native macOS alert ceremony
  /// at a time, and delivers the signed response or error back to the caller.
  @MainActor
  internal final class WebEidCoordinator {
    // MARK: Nested Types

    private enum Constants {
      static let uninitializedToken: Int32 = -1
      static let fallbackPollIntervalMilliseconds = 500
    }

    // MARK: Static Properties

    internal static let shared = WebEidCoordinator()

    /// Whether a Web eID browser request launched the app purely to show a
    /// Web eID prompt, so the main status window should stay closed.
    ///
    /// Checks the shared App Group bridge in addition to launch arguments
    /// because macOS App Sandbox drops `NSWorkspace.OpenConfiguration.arguments`
    /// from sandboxed app extensions.
    internal static let isWebEidLaunch =
      ProcessInfo.processInfo.arguments.contains(WebEidValues.webEidLaunchArgument)
      || WebEidBridgeStore.shared.hasPendingUnexpiredRequest()

    /// Whether the main status window should remain hidden at launch.
    internal static var suppressesStatusWindow: Bool {
      RefineIDApp.hostsUnitTests || isWebEidLaunch
    }

    // MARK: Properties

    internal var activeCancelled: Bool {
      cancellationRequested || activeNonce.map { store.isCancelled(nonce: $0) } == true
    }

    /// Whether a Web eID prompt or card operation is currently in progress.
    internal var hasActiveRequest: Bool {
      activeNonce != nil
    }

    private let store = WebEidBridgeStore.shared
    private var notificationToken: Int32 = Constants.uninitializedToken
    private var cancellationToken: Int32 = Constants.uninitializedToken
    private var guiPresence: FileHandle?
    private var cancellationRequested = false
    private var activeNonce: UUID?
    private var activeExpiresAt: Date?
    private var activeDelivered = false
    private var activeTask: Task<Void, Never>?
    private var fallbackPollTask: Task<Void, Never>?
    private var started = false

    // MARK: Lifecycle

    private init() {
      // Singleton coordinator.
    }

    // MARK: Functions

    /// Registers the Darwin notification listener and drains any request
    /// waiting from a browser-triggered cold launch.
    internal func start() {
      guard !started, !RefineIDApp.hostsUnitTests else { return }
      let status = notify_register_dispatch(
        WebEidValues.requestNotification,
        &notificationToken,
        DispatchQueue.main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.drainPendingRequests()
        }
      }
      if status == NOTIFY_STATUS_OK {
        started = true
      } else {
        startFallbackPolling()
      }
      let cancellationStatus = notify_register_dispatch(
        WebEidValues.cancelNotification,
        &cancellationToken,
        DispatchQueue.main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.checkBrowserCancellation()
        }
      }
      if cancellationStatus != NOTIFY_STATUS_OK {
        #if DEBUG
          DevErrorLog.report("Web eID could not subscribe to browser cancellations", source: .app)
        #endif
      }
      do {
        guiPresence = try WebEidAppPresence.claim(in: store)
        #if DEBUG
          if guiPresence == nil {
            DevErrorLog.report("Web eID GUI presence is held by another process", source: .app)
          }
        #endif
      } catch {
        #if DEBUG
          DevErrorLog.report("Web eID could not publish GUI presence", source: .app)
        #endif
      }
      drainPendingRequests()
    }

    private func checkBrowserCancellation() {
      guard let activeNonce, store.isCancelled(nonce: activeNonce) else { return }
      cancellationRequested = true
      WebEidNativeAlert.abortActiveAlert()
    }

    /// Cancels any active Web eID ceremony immediately (for example on app quit)
    /// and synchronously delivers `ERR_WEBEID_USER_CANCELLED` to the browser before
    /// aborting any active Web eID alert.
    internal func cancelActiveRequest() {
      guard let nonce = activeNonce, let expiresAt = activeExpiresAt else { return }
      cancellationRequested = true
      if !activeDelivered {
        activeDelivered = true
        deliver(
          WebEidBridgeResponse(nonce: nonce, error: Self.cancelledError),
          expiresAt: expiresAt
        )
      }
      WebEidNativeAlert.abortActiveAlert()
    }

    internal func deliver(_ response: WebEidBridgeResponse, expiresAt: Date) {
      guard Date() < expiresAt else { return }
      _ = store.writeResponse(response)
      notify_post(WebEidValues.responseNotification)
    }

    private func startFallbackPolling() {
      guard fallbackPollTask == nil else { return }
      started = true
      fallbackPollTask = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(Constants.fallbackPollIntervalMilliseconds))
          guard !Task.isCancelled, let self else { break }
          drainPendingRequests()
        }
      }
    }

    private func drainPendingRequests() {
      while let request = store.takeOldestPendingRequest() {
        handle(request)
      }
    }

    private func handle(_ request: WebEidBridgeRequest) {
      guard request.expiresAt > Date(), !store.isCancelled(nonce: request.nonce) else {
        store.removeCancellation(nonce: request.nonce)
        return
      }
      if case .status = request.command {
        deliver(
          WebEidBridgeResponse(
            nonce: request.nonce,
            payload: .status(version: WebEidValues.compatibleProtocolVersion)
          ),
          expiresAt: request.expiresAt
        )
        return
      }
      guard activeNonce == nil else {
        deliver(
          WebEidBridgeResponse(
            nonce: request.nonce,
            error: WebEidError(
              code: .actionPending,
              message: "Another Web eID request is already in progress"
            )
          ),
          expiresAt: request.expiresAt
        )
        return
      }
      beginCeremony(for: request)
    }

    private func beginCeremony(for request: WebEidBridgeRequest) {
      guard activeNonce == nil else { return }
      activeNonce = request.nonce
      activeExpiresAt = request.expiresAt
      activeDelivered = false
      cancellationRequested = false
      activeTask = Task { [weak self] in
        guard let self else { return }
        let result = await runCeremony(for: request)
        finishActiveRequest(nonce: request.nonce, expiresAt: request.expiresAt, result: result)
      }
    }

    private func finishActiveRequest(
      nonce: UUID,
      expiresAt: Date,
      result: Result<WebEidResponsePayload, WebEidError>
    ) {
      guard activeNonce == nonce else { return }
      let alreadyDelivered = activeDelivered
      let wasCancelled = activeCancelled
      store.removeCancellation(nonce: nonce)
      activeNonce = nil
      activeExpiresAt = nil
      activeDelivered = false
      cancellationRequested = false
      activeTask = nil
      if !alreadyDelivered, !wasCancelled {
        let response: WebEidBridgeResponse =
          switch result {
          case .success(let payload):
            WebEidBridgeResponse(nonce: nonce, payload: payload)

          case .failure(let error):
            WebEidBridgeResponse(nonce: nonce, error: error)
          }
        deliver(response, expiresAt: expiresAt)
      }
      CardIssueAttention.shared.noteWebEidRequestEnded()
      drainPendingRequests()
    }
  }

#endif
