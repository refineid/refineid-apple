// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Named protocol, cryptographic, and IPC constants for the Web eID v2
/// browser-extension protocol.
public enum WebEidValues {
  /// Authentication token format identifier (Web eID architecture specification).
  public static let tokenFormat = "web-eid:1.0"

  /// SemVer reported to `web-eid.js` for protocol v2.x compatibility.
  public static let compatibleProtocolVersion = "2.6.0"

  /// Public release-URL prefix carried in `appVersion` of authentication tokens.
  public static let appVersionPrefix = "https://www.refineid.fi/releases/"

  /// Minimum character count for a 256-bit Base64 challenge nonce (`web-eid-app`).
  public static let minimumChallengeNonceLength = 44

  /// Maximum character count for a challenge nonce (`web-eid-app`).
  public static let maximumChallengeNonceLength = 128

  /// Maximum length of a `hashFunction` algorithm name string (`"SHA3-512"`).
  public static let maximumHashFunctionNameLength = 8

  /// Default user-interaction timeout in seconds (2 minutes, `web-eid.js`).
  public static let defaultUserInteractionTimeoutSeconds: TimeInterval = 120

  /// Minimum clamped bridge wait timeout in seconds.
  public static let minimumBridgeTimeoutSeconds: TimeInterval = 5

  /// Maximum clamped bridge wait timeout in seconds.
  public static let maximumBridgeTimeoutSeconds: TimeInterval = 300

  /// Age after which orphaned bridge files are swept from the App Group folder.
  public static let staleBridgeFileAgeSeconds: TimeInterval = 300

  /// Extra retention window after a request's interaction deadline during which
  /// an already-completed or terminal response may still be written for Safari.
  public static let responseDeliveryGraceSeconds: TimeInterval = 30

  /// Default retention duration for early native-auth cancellations in seconds.
  public static let earlyCancelRetentionSeconds: Int64 = 60

  /// Default maximum number of retained early native-auth cancellations.
  public static let maxEarlyCancelEntries = 32

  /// Milliseconds per second for converting JS `userInteractionTimeout`.
  public static let millisecondsPerSecond: TimeInterval = 1_000

  /// Required URL scheme for Web eID relying-party origins.
  public static let requiredOriginScheme = "https"

  /// Shared App Group identifier linking RefineID and its Safari Web Extension.
  public static let appGroupIdentifier = "group.fi.refineid.RefineID"

  /// Bundle identifier of the containing macOS RefineID application.
  public static let containingAppBundleIdentifier = "fi.refineid.ReFineID"

  /// Launch argument passed when Safari wakes RefineID purely for Web eID so
  /// the main status window stays suppressed.
  public static let webEidLaunchArgument = "--web-eid-bridge"

  /// Custom URL scheme used on iOS to hand off a pending Web eID request from
  /// Mobile Safari to RefineID.
  public static let iosLaunchURLScheme = "refineid"

  /// Host component of the iOS Web eID handoff URL (`refineid://web-eid?nonce=...`).
  public static let iosLaunchURLHost = "web-eid"

  /// Query parameter name carrying the opaque request UUID on iOS handoff URLs.
  public static let iosLaunchNonceQueryItem = "nonce"

  /// Native reply marker telling `background.js` and `content.js` to switch to
  /// RefineID via the iOS URL scheme and poll for the completed response.
  public static let iosHandoffKind = "ios-app"

  /// Subdirectory name inside the App Group container for Web eID IPC files.
  public static let bridgeDirectoryName = "WebEidBridge"

  /// Darwin notification posted when a new Web eID request is written.
  public static let requestNotification = "fi.refineid.webeid.request"

  /// Darwin notification posted when a Web eID response is written.
  public static let responseNotification = "fi.refineid.webeid.response"

  /// Darwin notification posted when Safari cancels a pending iOS Web eID request.
  public static let cancelNotification = "fi.refineid.webeid.cancel"

  /// Filename prefix for per-ceremony iOS fresh-PIN lease files.
  public static let freshPinLeaseFilePrefix = "fresh-pin-lease-"

  /// Filename prefix for per-ceremony iOS token fresh-PIN confirmation receipts.
  public static let freshPinReceiptFilePrefix = "fresh-pin-ack-"

  /// Filename prefix for cross-process early cancellation tombstones.
  public static let freshPinCancelFilePrefix = "fresh-pin-cancel-"

  /// Filename suffix for fresh-PIN lease and receipt files.
  public static let freshPinFileSuffix = ".json"

  /// Never-unlinked advisory lock filename serializing cross-process lease and
  /// receipt transitions inside the private App Group bridge directory.
  public static let freshPinLockFileName = ".fresh-pin.lock"

  /// Required SHA-256 digest byte length for fresh-PIN lease and receipt bindings.
  public static let freshPinDigestByteCount = 32

  /// POSIX mode `0700` for the private Web eID IPC directory.
  public static let bridgeDirectoryPermissions = 0o700

  /// POSIX mode `0600` for Web eID IPC request/response files.
  public static let bridgeFilePermissions = 0o600

  /// JWS algorithm identifier for ECDSA P-256 with SHA-256.
  public static let jwsEs256 = "ES256"

  /// JWS algorithm identifier for ECDSA P-384 with SHA-384.
  public static let jwsEs384 = "ES384"

  /// JWS algorithm identifier for RSASSA-PKCS1-v1_5 with SHA-256.
  public static let jwsRs256 = "RS256"

  /// Web eID `cryptoAlgorithm` identifier for elliptic-curve keys.
  public static let cryptoAlgorithmEcc = "ECC"

  /// Web eID `cryptoAlgorithm` identifier for RSA keys.
  public static let cryptoAlgorithmRsa = "RSA"

  /// Web eID `paddingScheme` identifier for unpadded ECDSA signatures.
  public static let paddingSchemeNone = "NONE"

  /// Web eID `paddingScheme` identifier for RSASSA-PKCS1-v1_5 signatures.
  public static let paddingSchemePkcs1 = "PKCS1.5"

  /// Builds the iOS handoff URL (`refineid://web-eid?nonce=<UUID>`) for `nonce`.
  public static func iosLaunchURL(nonce: UUID) -> URL {
    var components = URLComponents()
    components.scheme = iosLaunchURLScheme
    components.host = iosLaunchURLHost
    components.queryItems = [
      URLQueryItem(name: iosLaunchNonceQueryItem, value: nonce.uuidString)
    ]
    guard let url = components.url else {
      preconditionFailure("Valid Web eID iOS handoff URL components must produce a URL")
    }
    return url
  }

  /// Extracts the opaque request UUID from a valid `refineid://web-eid?nonce=<UUID>`
  /// handoff URL, rejecting every other scheme, host, path, or query shape.
  public static func nonce(fromIOSLaunchURL url: URL) -> UUID? {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return nil
    }
    guard
      components.scheme?.lowercased() == iosLaunchURLScheme,
      components.host?.lowercased() == iosLaunchURLHost,
      components.user == nil,
      components.password == nil,
      components.port == nil,
      components.fragment == nil,
      components.path.isEmpty || components.path == "/"
    else {
      return nil
    }
    let queryItems = components.queryItems ?? []
    guard
      queryItems.count == 1,
      let item = queryItems.first,
      item.name == iosLaunchNonceQueryItem,
      let rawValue = item.value,
      let nonce = UUID(uuidString: rawValue)
    else {
      return nil
    }
    return nonce
  }
}
