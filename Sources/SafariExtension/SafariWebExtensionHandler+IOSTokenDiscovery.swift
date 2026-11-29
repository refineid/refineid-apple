// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import CryptoTokenKit
  import Foundation
  import LocalAuthentication
  import Security

  /// Non-interactive certificate discovery and targeted private-key resolution
  /// for native iOS in-Safari Web eID authentication.
  ///
  /// Enumerates published `com.apple.token` certificates with a non-interactive
  /// `LAContext` so foreign providers are never prompted or resolved. Preserves
  /// indeterminate ownership, watcher slot transport, and malformed certificate
  /// extension results through ``WebEidTokenSelector``, then applies the
  /// origin-bearing `LAContext` exclusively when fetching the single winning
  /// local RefineID private key.
  extension SafariWebExtensionHandler {
    /// Serializes all access to the shared `TKTokenWatcher` under a lock so it
    /// is safely shared across Swift 6 concurrency domains.
    private final class LockedTokenWatcher: @unchecked Sendable {
      private let lock = NSLock()
      private let watcher = TKTokenWatcher()

      func slotName(forTokenID tokenID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return watcher.tokenInfo(forTokenID: tokenID)?.slotName
      }
    }

    private struct DiscoveredCandidate {
      let tokenID: String
      let publicKeyHash: Data
      let certificateDER: Data
      let profile: CardKeyProfile
    }

    private struct CollectedCandidates {
      let candidates: [WebEidTokenSelector.Candidate]
      let discovered: [DiscoveredCandidate?]
      let hasIndeterminateProviderRow: Bool
    }

    internal enum IdentityDiscoveryOutcome {
      case cancelled
      case fallbackToApp
      case nativeFatal
      case selected(ResolvedTokenIdentity)
    }

    /// Immutable signing material; `SecKey` is thread-safe once constructed.
    internal struct ResolvedTokenIdentity: @unchecked Sendable {
      internal let certificateDER: Data
      internal let profile: CardKeyProfile
      internal let privateKey: SecKey
    }

    private static let tokenWatcher = LockedTokenWatcher()

    internal static func warmTokenWatcher() {
      _ = Self.tokenWatcher
    }

    internal static func selectTokenIdentity(
      authContext: LAContext
    ) -> IdentityDiscoveryOutcome {
      let discoveryContext = LAContext()
      discoveryContext.interactionNotAllowed = true
      let query: [String: Any] = [
        kSecClass as String: kSecClassCertificate,
        kSecAttrAccessGroup as String: kSecAttrAccessGroupToken as String,
        kSecMatchLimit as String: kSecMatchLimitAll,
        kSecReturnAttributes as String: true,
        kSecReturnData as String: true,
        kSecUseAuthenticationContext as String: discoveryContext,
      ]
      var rawResult: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &rawResult)
      guard status == errSecSuccess else {
        return Self.outcome(forSecurityStatus: status)
      }
      guard let entries = rawResult as? [[String: Any]], !entries.isEmpty else {
        return .fallbackToApp
      }
      let collected = Self.collectCandidates(from: entries)
      guard
        case .selected(let index) = WebEidTokenSelector.select(
          from: collected.candidates,
          hasIndeterminateProviderRow: collected.hasIndeterminateProviderRow
        ),
        let chosen = collected.discovered[index]
      else {
        return .fallbackToApp
      }
      return Self.resolveSelectedPrivateKey(chosen, authContext: authContext)
    }

    private static func collectCandidates(
      from entries: [[String: Any]]
    ) -> CollectedCandidates {
      var candidates: [WebEidTokenSelector.Candidate] = []
      var discovered: [DiscoveredCandidate?] = []
      var hasIndeterminateProviderRow = false
      for entry in entries {
        guard
          let tokenID = entry[kSecAttrTokenID as String] as? String,
          !tokenID.isEmpty
        else {
          hasIndeterminateProviderRow = true
          continue
        }
        guard WebEidTokenSelector.isOwnedTokenID(tokenID) else {
          continue
        }
        let inspected = Self.inspectOwnedCertificateEntry(entry, tokenID: tokenID)
        candidates.append(inspected.candidate)
        discovered.append(inspected.discovered)
      }
      return CollectedCandidates(
        candidates: candidates,
        discovered: discovered,
        hasIndeterminateProviderRow: hasIndeterminateProviderRow
      )
    }

    private static func inspectOwnedCertificateEntry(
      _ entry: [String: Any],
      tokenID: String
    ) -> (candidate: WebEidTokenSelector.Candidate, discovered: DiscoveredCandidate?) {
      let slotTransport: WebEidTokenSelector.SlotTransport =
        if let slotName = Self.tokenWatcher.slotName(forTokenID: tokenID), !slotName.isEmpty {
          CardTransport.transport(forSlotNamed: slotName) == .reader ? .reader : .nonReader
        } else {
          .unknown
        }
      guard
        let certDER = entry[kSecValueData as String] as? Data,
        let facts = CertificateFacts(der: certDER),
        !facts.hasMalformedAuthenticationProfile,
        let certificate = SecCertificateCreateWithData(nil, certDER as CFData),
        let publicKey = SecCertificateCopyKey(certificate)
      else {
        return (Self.unresolvedCandidate(tokenID: tokenID, slotTransport: slotTransport), nil)
      }
      guard facts.isAuthenticationLeaf else {
        return (
          WebEidTokenSelector.Candidate(
            tokenID: tokenID,
            slotTransport: slotTransport,
            isAuthenticationIdentity: false
          ),
          nil
        )
      }
      guard
        let profile = CardKeyProfile.resolve(fromPublicKey: publicKey),
        let publicKeyHash = entry[kSecAttrPublicKeyHash as String] as? Data
      else {
        return (Self.unresolvedCandidate(tokenID: tokenID, slotTransport: slotTransport), nil)
      }
      return (
        WebEidTokenSelector.Candidate(
          tokenID: tokenID,
          slotTransport: slotTransport,
          isAuthenticationIdentity: true
        ),
        DiscoveredCandidate(
          tokenID: tokenID,
          publicKeyHash: publicKeyHash,
          certificateDER: certDER,
          profile: profile
        )
      )
    }

    private static func unresolvedCandidate(
      tokenID: String,
      slotTransport: WebEidTokenSelector.SlotTransport
    ) -> WebEidTokenSelector.Candidate {
      WebEidTokenSelector.Candidate(
        tokenID: tokenID,
        slotTransport: slotTransport,
        isAuthenticationIdentity: false,
        isUnresolved: true
      )
    }

    private static func resolveSelectedPrivateKey(
      _ chosen: DiscoveredCandidate,
      authContext: LAContext
    ) -> IdentityDiscoveryOutcome {
      let query: [String: Any] = [
        kSecClass as String: kSecClassKey,
        kSecAttrAccessGroup as String: kSecAttrAccessGroupToken as String,
        kSecAttrTokenID as String: chosen.tokenID,
        kSecAttrApplicationLabel as String: chosen.publicKeyHash,
        kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        kSecMatchLimit as String: kSecMatchLimitOne,
        kSecReturnRef as String: true,
        kSecUseAuthenticationContext as String: authContext,
      ]
      var rawKey: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &rawKey)
      guard status == errSecSuccess else {
        return Self.outcome(forSecurityStatus: status)
      }
      guard let rawKey, CFGetTypeID(rawKey) == SecKeyGetTypeID() else {
        return .fallbackToApp
      }
      let privateKey = unsafeDowncast(rawKey as AnyObject, to: SecKey.self)
      return .selected(
        ResolvedTokenIdentity(
          certificateDER: chosen.certificateDER,
          profile: chosen.profile,
          privateKey: privateKey
        )
      )
    }

    private static func outcome(forSecurityStatus status: OSStatus) -> IdentityDiscoveryOutcome {
      switch WebEidTokenErrorDisposition.classify(
        domain: NSOSStatusErrorDomain,
        code: Int(status)
      ) {
      case .userCancelled:
        .cancelled

      case .fallbackToApp:
        .fallbackToApp

      case .nativeFatal:
        .nativeFatal
      }
    }
  }

#endif
