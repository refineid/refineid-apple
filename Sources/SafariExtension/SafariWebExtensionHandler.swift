// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation
import SafariServices

#if canImport(Darwin)
  import notify
  import os
#endif

#if os(macOS)
  import AppKit
#endif

/// Native messaging handler for the RefineID Safari Web Extension.
///
/// Answers `status` immediately with the Web eID v2.x compatible version and
/// bridges interactive card commands (`authenticate`, `get-signing-certificate`,
/// `sign`) to the containing `RefineID.app` over the shared App Group container.
internal final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
  private final class CarriedCompletion: @unchecked Sendable {
    let context: NSExtensionContext
    let item: NSExtensionItem

    init(context: NSExtensionContext, item: NSExtensionItem) {
      self.context = context
      self.item = item
    }
  }

  internal static let cancelNativeCommandName = "cancel-native"

  internal static let logger = Logger(
    subsystem: "fi.refineid.ReFineID",
    category: "safari-web-eid"
  )

  #if os(macOS)
    private static let pollIntervalMilliseconds = 150
    private static let containingAppAncestorDepth = 3
    private static let bridgeQueue = DispatchQueue(label: "fi.refineid.webeid.safari-bridge")
    nonisolated(unsafe) private static var activeWaits: [UUID: WebEidBridgeWaitCoordinator] = [:]
  #endif

  override internal init() {
    super.init()
    #if os(iOS)
      Self.warmTokenWatcher()
    #endif
  }

  internal static func traceDebug(_ event: WebEidDebugTraceEvent) {
    #if DEBUG
      WebEidBridgeStore.shared.appendDebugTrace(event)
    #endif
  }

  internal static func completeError(
    _ context: NSExtensionContext,
    code: WebEidErrorCode,
    message: String
  ) {
    let payload = WebEidError(code: code, message: message).responseDictionary()
    Self.complete(context, dictionary: payload)
  }

  internal static func complete(_ context: NSExtensionContext, dictionary: [String: Any]) {
    let response = NSExtensionItem()
    response.userInfo = [SFExtensionMessageKey: dictionary]
    if Thread.isMainThread {
      context.completeRequest(returningItems: [response], completionHandler: nil)
    } else {
      let carried = CarriedCompletion(context: context, item: response)
      DispatchQueue.main.async {
        carried.context.completeRequest(returningItems: [carried.item], completionHandler: nil)
      }
    }
  }

  private static func clampedTimeout(from message: [String: Any]) -> TimeInterval {
    guard
      let milliseconds = message["timeout"] as? Double,
      milliseconds.isFinite,
      milliseconds > 0
    else {
      return WebEidValues.defaultUserInteractionTimeoutSeconds
    }
    let seconds = milliseconds / WebEidValues.millisecondsPerSecond
    return min(
      max(seconds, WebEidValues.minimumBridgeTimeoutSeconds),
      WebEidValues.maximumBridgeTimeoutSeconds
    )
  }

  #if os(macOS)
    private static func containingAppURL() -> URL? {
      var candidate = Bundle.main.bundleURL
      for _ in 0..<Self.containingAppAncestorDepth {
        candidate.deleteLastPathComponent()
      }
      guard candidate.pathExtension == "app" else { return nil }
      return candidate
    }
  #endif

  internal func beginRequest(with context: NSExtensionContext) {
    let item = context.inputItems.first as? NSExtensionItem
    guard let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] else {
      Self.traceDebug(.missingPayload)
      Self.completeError(
        context,
        code: .nativeInvalidArgument,
        message: "Missing Web eID native message payload"
      )
      return
    }
    #if os(iOS)
      if handleIOSControlCommand(message, context: context) {
        return
      }
    #else
      if (message["command"] as? String) == Self.cancelNativeCommandName {
        Self.complete(context, dictionary: ["cancelled": false])
        return
      }
    #endif
    let command: WebEidCommand
    do {
      command = try WebEidCommand.parse(dictionary: message)
    } catch let error as WebEidError {
      Self.traceDebug(.parseFailed(code: error.code))
      Self.complete(context, dictionary: error.responseDictionary())
      return
    } catch {
      Self.traceDebug(.parseFailed(code: nil))
      Self.completeError(
        context,
        code: .nativeInvalidArgument,
        message: "Invalid Web eID native request"
      )
      return
    }
    if case .status = command {
      Self.traceDebug(.statusOK)
      let payload = WebEidResponsePayload.status(version: WebEidValues.compatibleProtocolVersion)
      Self.complete(context, dictionary: payload.toDictionary())
      return
    }
    let timeoutSeconds = Self.clampedTimeout(from: message)
    dispatchInteractive(
      command: command,
      timeoutSeconds: timeoutSeconds,
      tabId: message["tabId"] as? Int,
      requestId: message["requestId"] as? String,
      context: context
    )
  }

  private func dispatchInteractive(
    command: WebEidCommand,
    timeoutSeconds: TimeInterval,
    tabId: Int?,
    requestId: String?,
    context: NSExtensionContext
  ) {
    #if os(iOS)
      if case .authenticate(let origin, let challengeNonce, _) = command {
        Self.authenticateWithNativeTokenOrFallback(
          IOSTokenAuthRequest(
            command: command,
            origin: origin,
            challengeNonce: challengeNonce,
            timeoutSeconds: timeoutSeconds,
            tabId: tabId,
            requestId: requestId,
            extensionContext: context
          )
        )
        return
      }
      Self.forwardToContainingApp(
        command: command,
        timeoutSeconds: timeoutSeconds,
        tabId: tabId,
        context: context
      )
    #else
      forwardToContainingApp(command: command, timeoutSeconds: timeoutSeconds, context: context)
    #endif
  }

  #if os(macOS)
    private func forwardToContainingApp(
      command: WebEidCommand,
      timeoutSeconds: TimeInterval,
      context: NSExtensionContext
    ) {
      let store = WebEidBridgeStore.shared
      let nonce = UUID()
      let createdAt = Date()
      let request = WebEidBridgeRequest(
        nonce: nonce,
        createdAt: createdAt,
        expiresAt: createdAt.addingTimeInterval(timeoutSeconds),
        command: command
      )
      guard store.writeRequest(request) else {
        Self.logger.error("web-eid: App Group container unavailable")
        Self.complete(
          context,
          dictionary: WebEidError(
            code: .nativeFatal,
            message: "RefineID App Group container is unavailable"
          ).responseDictionary()
        )
        return
      }

      let coordinator = WebEidBridgeWaitCoordinator(
        nonce: nonce,
        store: store,
        queue: Self.bridgeQueue,
        timeoutSeconds: timeoutSeconds,
        pollIntervalMilliseconds: Self.pollIntervalMilliseconds
      ) { dictionary in
        Self.activeWaits.removeValue(forKey: nonce)
        Self.complete(context, dictionary: dictionary)
      }
      Self.bridgeQueue.sync {
        Self.activeWaits[nonce] = coordinator
        coordinator.start()
      }

      notify_post(WebEidValues.requestNotification)
      launchContainingApp()
    }

    private func launchContainingApp() {
      guard let appURL = Self.containingAppURL() else {
        Self.logger.error("web-eid: containing RefineID.app URL could not be resolved")
        return
      }
      let targetURL = appURL.standardizedFileURL
      let running = NSRunningApplication.runningApplications(
        withBundleIdentifier: WebEidValues.containingAppBundleIdentifier
      )
      if running.contains(where: { app in
        !app.isTerminated && app.bundleURL?.standardizedFileURL == targetURL
      }) {
        return
      }
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = false
      configuration.arguments = [WebEidValues.webEidLaunchArgument]
      NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
        if let error {
          Self.logger.error(
            "web-eid: failed to launch containing app: \(error.localizedDescription, privacy: .public)"
          )
        }
      }
    }
  #endif
}
