// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Persisted sender binding for an active iOS Safari Web eID handoff.
///
/// Stored alongside the App Group bridge request so Safari poll and cancel
/// requests remain bound to their initiating HTTPS origin, tab, and Web eID
/// action even if iOS evicts the non-persistent extension background page
/// while RefineID is in the foreground.
public struct WebEidHandoffBinding: Codable, Equatable, Sendable {
  /// Opaque single-use request identifier shared with the handoff URL.
  public let nonce: UUID

  /// Verified HTTPS origin captured from the browser extension `sender`.
  public let origin: String

  /// Original Web eID action (`web-eid:authenticate`, `web-eid:get-signing-certificate`,
  /// or `web-eid:sign`) derived from the parsed command.
  public let action: String

  /// Initiating browser tab identifier when reported by Safari.
  public let tabId: Int?

  /// Absolute UTC expiry matching the bridged ``WebEidBridgeRequest``.
  public let expiresAt: Date

  /// Creates a persisted sender binding for one iOS Safari Web eID handoff.
  public init(
    nonce: UUID,
    origin: String,
    action: String,
    tabId: Int?,
    expiresAt: Date
  ) {
    self.nonce = nonce
    self.origin = origin
    self.action = action
    self.tabId = tabId
    self.expiresAt = expiresAt
  }
}
