// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation
  import notify

  /// Two-phase iOS Safari Web eID handoff (`enqueue`, `poll`, `cancel`) backed
  /// by persisted App Group sender bindings so extension background eviction
  /// never loses ownership of a live ceremony.
  extension SafariWebExtensionHandler {
    private static let pollCommandName = "poll"
    private static let cancelCommandName = "cancel"
    private static let cancelNativeCommandName = "cancel-native"

    private static func handoffMetadata(for command: WebEidCommand) -> (
      origin: String, action: WebEidDebugTraceEvent.Action
    )? {
      switch command {
      case .authenticate(let origin, _, _):
        (origin.value, .authenticate)

      case .getSigningCertificate(let origin, _):
        (origin.value, .getSigningCertificate)

      case .sign(let request):
        (request.origin.value, .sign)

      case .status:
        nil
      }
    }

    private static func bindingMatches(
      _ binding: WebEidHandoffBinding,
      message: [String: Any]
    ) -> Bool {
      guard
        let rawOrigin = message["origin"] as? String,
        rawOrigin == binding.origin
      else {
        return false
      }
      if let expectedTabId = binding.tabId {
        guard let senderTabId = message["tabId"] as? Int, senderTabId == expectedTabId else {
          return false
        }
      }
      return true
    }

    internal static func forwardToContainingApp(
      command: WebEidCommand,
      timeoutSeconds: TimeInterval,
      tabId: Int?,
      context: NSExtensionContext
    ) {
      guard let metadata = Self.handoffMetadata(for: command) else {
        Self.completeError(
          context,
          code: .nativeInvalidArgument,
          message: "Unsupported interactive Web eID command"
        )
        return
      }
      let store = WebEidBridgeStore.shared
      let nonce = UUID()
      let createdAt = Date()
      let expiresAt = createdAt.addingTimeInterval(timeoutSeconds)
      let request = WebEidBridgeRequest(
        nonce: nonce,
        createdAt: createdAt,
        expiresAt: expiresAt,
        command: command
      )
      let binding = WebEidHandoffBinding(
        nonce: nonce,
        origin: metadata.origin,
        action: metadata.action.rawValue,
        tabId: tabId,
        expiresAt: expiresAt
      )
      guard store.writeHandoffBinding(binding), store.writeRequest(request) else {
        store.removeHandoffBinding(nonce: nonce)
        store.removeRequest(nonce: nonce)
        Self.traceDebug(.bridgeWriteFailed(action: metadata.action))
        Self.logger.error("web-eid: App Group container unavailable")
        Self.completeError(
          context,
          code: .nativeFatal,
          message: "RefineID App Group container is unavailable"
        )
        return
      }
      Self.traceDebug(.iosHandoff(action: metadata.action))
      let expiresAtMs = Int(
        (expiresAt.timeIntervalSince1970 * WebEidValues.millisecondsPerSecond).rounded()
      )
      Self.complete(
        context,
        dictionary: [
          "handoff": WebEidValues.iosHandoffKind,
          "nonce": nonce.uuidString,
          "launchUrl": WebEidValues.iosLaunchURL(nonce: nonce).absoluteString,
          "expiresAtMs": expiresAtMs,
        ]
      )
    }

    internal func handleIOSControlCommand(
      _ message: [String: Any],
      context: NSExtensionContext
    ) -> Bool {
      guard let rawCommand = message["command"] as? String else { return false }
      if rawCommand == Self.cancelNativeCommandName {
        let cancelled: Bool
        if let rawRequestId = message["requestId"] as? String,
          !rawRequestId.isEmpty,
          let rawOrigin = message["origin"] as? String,
          let normalizedOrigin = WebEidOrigin(rawOrigin)?.value
        {
          cancelled = Self.cancelActiveNativeAuth(
            requestId: rawRequestId,
            origin: normalizedOrigin,
            tabId: message["tabId"] as? Int
          )
        } else {
          cancelled = false
        }
        Self.complete(context, dictionary: ["cancelled": cancelled])
        return true
      }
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

      if rawCommand == Self.pollCommandName {
        handleIOSPoll(nonce: nonce, message: message, context: context)
      } else {
        handleIOSCancel(nonce: nonce, message: message, context: context)
      }
      return true
    }

    private func handleIOSPoll(
      nonce: UUID,
      message: [String: Any],
      context: NSExtensionContext
    ) {
      let store = WebEidBridgeStore.shared
      guard
        let binding = store.readHandoffBinding(nonce: nonce),
        Self.bindingMatches(binding, message: message)
      else {
        Self.complete(
          context,
          dictionary: WebEidError(
            code: .nativeInvalidArgument,
            message: "No matching active Web eID handoff"
          ).responseDictionary()
        )
        return
      }
      if let response = store.takeResponse(nonce: nonce) {
        store.removeHandoffBinding(nonce: nonce)
        if let action = WebEidDebugTraceEvent.Action(actionString: binding.action) {
          Self.traceDebug(.pollDelivered(action: action, errorCode: response.error?.code))
        }
        var payload = response.toExtensionDictionary()
        payload["handoffAction"] = binding.action
        Self.complete(context, dictionary: payload)
      } else {
        Self.complete(context, dictionary: ["pending": true, "handoffAction": binding.action])
      }
    }

    private func handleIOSCancel(
      nonce: UUID,
      message: [String: Any],
      context: NSExtensionContext
    ) {
      let store = WebEidBridgeStore.shared
      guard let binding = store.readHandoffBinding(nonce: nonce) else {
        Self.complete(context, dictionary: ["cancelled": true])
        return
      }
      guard Self.bindingMatches(binding, message: message) else {
        Self.complete(
          context,
          dictionary: WebEidError(
            code: .nativeInvalidArgument,
            message: "No matching active Web eID handoff"
          ).responseDictionary()
        )
        return
      }
      store.removeRequest(nonce: nonce)
      if !store.writeCancellation(nonce: nonce) {
        Self.logger.error("web-eid: failed to persist iOS cancellation marker")
      }
      store.removeHandoffBinding(nonce: nonce)
      _ = store.takeResponse(nonce: nonce)
      notify_post(WebEidValues.cancelNotification)
      Self.complete(context, dictionary: ["cancelled": true, "handoffAction": binding.action])
    }
  }

#endif
