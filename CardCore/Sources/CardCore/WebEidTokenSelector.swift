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

    /// Whether the leaf certificate carries a supported Web eID key profile.
    public let isSupportedProfile: Bool

    /// Creates a token selection candidate.
    public init(tokenID: String, hasPhysicalReaderSlot: Bool, isSupportedProfile: Bool) {
      self.tokenID = tokenID
      self.hasPhysicalReaderSlot = hasPhysicalReaderSlot
      self.isSupportedProfile = isSupportedProfile
    }
  }

  /// Selection outcome: either one unambiguous candidate index or handoff.
  public enum Selection: Equatable, Sendable {
    case fallbackToApp
    case selected(index: Int)
  }

  /// Whether `tokenID` names a RefineID card or remote-card identity token
  /// eligible for Web eID authentication (excluding credential-only entries
  /// and displaced legacy tokens).
  public static func isEligibleTokenID(_ tokenID: String) -> Bool {
    let credentialEntryPrefix =
      CardTokenNamespace.tokenPrefix + DriverConfiguredCredentials.configurationInstanceID
    if tokenID.hasPrefix(credentialEntryPrefix) {
      return false
    }
    if CardTokenNamespace.isDisplacedRemoteCardToken(tokenIdentifier: tokenID) {
      return false
    }
    return tokenID.hasPrefix(CardTokenNamespace.tokenPrefix)
      || tokenID.hasPrefix(PersistentTokenIdentity.tokenPrefix)
  }

  /// Selects one unambiguous RefineID token, preferring a uniquely active
  /// physical reader token when multiple primed identities are present.
  public static func select(from candidates: [Candidate]) -> Selection {
    let eligible = candidates.enumerated().filter { _, candidate in
      candidate.isSupportedProfile && isEligibleTokenID(candidate.tokenID)
    }
    if eligible.count == 1, let only = eligible.first {
      return .selected(index: only.offset)
    }
    let physical = eligible.filter { _, candidate in
      candidate.hasPhysicalReaderSlot
    }
    if physical.count == 1, let only = physical.first {
      return .selected(index: only.offset)
    }
    return .fallbackToApp
  }
}
