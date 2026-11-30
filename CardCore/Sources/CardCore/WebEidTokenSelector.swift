// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Pure selection rules for choosing a published RefineID CryptoTokenKit
/// identity for in-Safari Web eID authentication.
public enum WebEidTokenSelector {
  /// Transport classification reported by `TKTokenWatcher` for a token slot.
  public enum SlotTransport: Equatable, Sendable {
    case nonReader
    case reader
    case unknown
  }

  /// One identity discovered in `com.apple.token`.
  public struct Candidate: Equatable, Sendable {
    /// Full CryptoTokenKit token identifier from `kSecAttrTokenID`.
    public let tokenID: String

    /// Transport classification of the backing slot (or `.unknown` when the
    /// watcher has no slot metadata yet).
    public let slotTransport: SlotTransport

    /// Whether the leaf certificate is a valid authentication leaf carrying a
    /// supported Web eID key profile (excluding non-repudiation/QES and CA certs).
    public let isAuthenticationIdentity: Bool

    /// Whether certificate extraction, key extraction, or extension parsing
    /// failed for a RefineID-owned identity (conservatively forces app handoff
    /// so incomplete data never collapses ambiguity onto another card).
    public let isUnresolved: Bool

    /// Creates a token selection candidate.
    public init(
      tokenID: String,
      slotTransport: SlotTransport,
      isAuthenticationIdentity: Bool,
      isUnresolved: Bool = false
    ) {
      self.tokenID = tokenID
      self.slotTransport = slotTransport
      self.isAuthenticationIdentity = isAuthenticationIdentity
      self.isUnresolved = isUnresolved
    }
  }

  /// Selection outcome: either one unambiguous local-card candidate index or handoff.
  public enum Selection: Equatable, Sendable {
    case fallbackToApp
    case selected(index: Int)
  }

  /// Whether `tokenID` names a local RefineID smart-card token eligible for
  /// in-Safari `SecKeyCreateSignature` (excluding credential-only entries and
  /// displaced legacy remote tokens).
  public static func isLocalCardTokenID(_ tokenID: String) -> Bool {
    let credentialEntryID =
      CardTokenNamespace.tokenPrefix + DriverConfiguredCredentials.configurationInstanceID
    if tokenID == credentialEntryID {
      return false
    }
    if CardTokenNamespace.isDisplacedRemoteCardToken(tokenIdentifier: tokenID) {
      return false
    }
    return tokenID.hasPrefix(CardTokenNamespace.tokenPrefix)
  }

  /// Whether `tokenID` names a RefineID remote-card (RAPP) persistent token.
  ///
  /// Remote RAPP tokens never run directly through in-Safari `SecKeyCreateSignature`
  /// because RAPP displays `"iOS CryptoTokenKit"` instead of the website origin;
  /// they always hand off to RefineID.app, and their presence alongside a primed
  /// NFC token makes non-reader selection ambiguous.
  public static func isRemoteTokenID(_ tokenID: String) -> Bool {
    tokenID.hasPrefix(PersistentTokenIdentity.tokenPrefix)
  }

  /// Whether `tokenID` belongs to either RefineID card or remote-card token
  /// provider (used to filter `com.apple.token` entries before inspecting any
  /// certificate or key references).
  public static func isOwnedTokenID(_ tokenID: String) -> Bool {
    isLocalCardTokenID(tokenID) || isRemoteTokenID(tokenID)
  }

  /// Selects one unambiguous local RefineID authentication identity, preferring
  /// a uniquely active physical reader card when multiple identities exist and
  /// all local candidates have known transport classifications.
  public static func select(
    from candidates: [Candidate],
    hasIndeterminateProviderRow: Bool = false
  ) -> Selection {
    guard !hasIndeterminateProviderRow else {
      return .fallbackToApp
    }
    let owned = candidates.enumerated().filter { _, candidate in
      isOwnedTokenID(candidate.tokenID)
    }
    if owned.contains(where: { _, candidate in candidate.isUnresolved }) {
      return .fallbackToApp
    }
    let authCandidates = owned.filter { _, candidate in
      candidate.isAuthenticationIdentity
    }
    if authCandidates.count == 1, let only = authCandidates.first {
      return isLocalCardTokenID(only.element.tokenID)
        ? .selected(index: only.offset)
        : .fallbackToApp
    }
    let localAuth = authCandidates.filter { _, candidate in
      isLocalCardTokenID(candidate.tokenID)
    }
    if localAuth.contains(where: { _, candidate in candidate.slotTransport == .unknown }) {
      return .fallbackToApp
    }
    let physicalLocal = localAuth.filter { _, candidate in
      candidate.slotTransport == .reader
    }
    if physicalLocal.count == 1, let only = physicalLocal.first {
      return .selected(index: only.offset)
    }
    return .fallbackToApp
  }
}
