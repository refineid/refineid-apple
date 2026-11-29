// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Pure selection rules for choosing a published RefineID CryptoTokenKit
/// identity for in-Safari Web eID authentication.
public enum WebEidTokenSelector {
  /// One identity discovered in `com.apple.token`.
  public struct Candidate: Equatable, Sendable {
    /// Full CryptoTokenKit token identifier from `kSecAttrTokenID`.
    public let tokenID: String

    /// Whether the token is backed by a currently attached contact reader slot.
    public let hasPhysicalReaderSlot: Bool

    /// Whether the leaf certificate is a valid authentication leaf carrying a
    /// supported Web eID key profile (excluding non-repudiation/QES and CA certs).
    public let isAuthenticationIdentity: Bool

    /// Whether certificate extraction or parsing failed for a RefineID-owned
    /// identity (conservatively forces app handoff so transient failures never
    /// collapse ambiguity onto another card).
    public let isUnresolved: Bool

    /// Creates a token selection candidate.
    public init(
      tokenID: String,
      hasPhysicalReaderSlot: Bool,
      isAuthenticationIdentity: Bool,
      isUnresolved: Bool = false
    ) {
      self.tokenID = tokenID
      self.hasPhysicalReaderSlot = hasPhysicalReaderSlot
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
    let credentialEntryPrefix =
      CardTokenNamespace.tokenPrefix + DriverConfiguredCredentials.configurationInstanceID
    if tokenID.hasPrefix(credentialEntryPrefix) {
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
  /// a uniquely active physical reader card when multiple identities exist.
  public static func select(from candidates: [Candidate]) -> Selection {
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
    let physicalLocal = authCandidates.filter { _, candidate in
      candidate.hasPhysicalReaderSlot && isLocalCardTokenID(candidate.tokenID)
    }
    if physicalLocal.count == 1, let only = physicalLocal.first {
      return .selected(index: only.offset)
    }
    return .fallbackToApp
  }
}
