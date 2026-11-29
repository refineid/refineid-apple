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
///
/// On macOS the handler waits synchronously for the response while waking the
/// containing app in the background. On iOS the handler returns an immediate
/// URL-scheme handoff descriptor and answers fast `poll` / `cancel` checks so
/// iOS background suspension during app switching never tears down the bridge.
internal final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
  private final class CarriedCompletion: @unchecked Sendable {
    let context: NSExtensionContext
    let item: NSExtensionItem

    init(context: NSExtensionContext, item: NSExtensionItem) {
      self.context = context
      self.item = item
    }
  }

  private static let logger = Logger(
    subsystem: "fi.refineid.ReFineID",
    category: "safari-web-eid"
  )

  #if os(macOS)
    private static let pollIntervalMilliseconds = 150
    private static let containingAppAncestorDepth = 3
    private static let bridgeQueue = DispatchQueue(label: "fi.refineid.webeid.safari-bridge")
    nonisolated(unsafe) private static var activeWaits: [UUID: WebEidBridgeWaitCoordinator] = [:]
  #endif

  #if os(iOS)
    private static let pollCommandName = "poll"
    private static let cancelCommandName = "cancel"
  #endif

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

  private static func complete(_ context: NSExtensionContext, dictionary: [String: Any]) {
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
      Self.complete(
        context,
        dictionary: WebEidError(
          code: .nativeInvalidArgument,
          message: "Missing Web eID native message payload"
        ).responseDictionary()
      )
      return
    }

    #if os(iOS)
      if handleIOSControlCommand(message, context: context) {
        return
      }
    #endif

    let command: WebEidCommand
    do {
      command = try WebEidCommand.parse(dictionary: message)
    } catch let error as WebEidError {
      Self.complete(context, dictionary: error.responseDictionary())
      return
    } catch {
      Self.complete(
        context,
        dictionary: WebEidError(
          code: .nativeInvalidArgument,
          message: "Invalid Web eID native request"
        ).responseDictionary()
      )
      return
    }

    if case .status = command {
      let payload = WebEidResponsePayload.status(
        version: WebEidValues.compatibleProtocolVersion
      )
      Self.complete(context, dictionary: payload.toDictionary())
      return
    }

    let timeoutSeconds = Self.clampedTimeout(from: message)
    forwardToContainingApp(command: command, timeoutSeconds: timeoutSeconds, context: context)
  }

  #if os(iOS)
    private func handleIOSControlCommand(
      _ message: [String: Any],
      context: NSExtensionContext
    ) -> Bool {
      guard let rawCommand = message["command"] as? String else { return false }
      guard rawCommand == Self.pollCommandName || rawCommand == Self.cancelCommandName else {
        return false
      }
      guard
        let rawNonce = message["nonce"] as? String,
        let nonce = UUID(uuidString: rawNonce)
      else {
        Self.complete(
          context,
          dictionary: WebEidError(
            code: .nativeInvalidArgument,
            message: "Invalid Web eID bridge nonce"
          ).responseDictionary()
        )
        return true
      }

      let store = WebEidBridgeStore.shared
      if rawCommand == Self.pollCommandName {
        if let response = store.takeResponse(nonce: nonce) {
          Self.complete(context, dictionary: response.toExtensionDictionary())
        } else {
          Self.complete(context, dictionary: ["pending": true])
        }
        return true
      }

      store.removeRequest(nonce: nonce)
      _ = store.writeCancellation(nonce: nonce)
      _ = store.takeResponse(nonce: nonce)
      notify_post(WebEidValues.cancelNotification)
      Self.complete(context, dictionary: ["cancelled": true])
      return true
    }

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

      let timeoutMs = Int((timeoutSeconds * WebEidValues.millisecondsPerSecond).rounded())
      Self.complete(
        context,
        dictionary: [
          "handoff": WebEidValues.iosHandoffKind,
          "nonce": nonce.uuidString,
          "launchUrl": WebEidValues.iosLaunchURL(nonce: nonce).absoluteString,
          "timeoutMs": timeoutMs,
        ]
      )
    }
  #endif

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
