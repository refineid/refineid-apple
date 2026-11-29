// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import CryptoTokenKit
  import Foundation
  import LocalAuthentication
  import os
  import Security

  /// Keychain identity discovery for native iOS in-Safari Web eID authentication.
  ///
  /// Filters `com.apple.token` entries by RefineID namespace before touching
  /// any certificate or private-key references, verifies RFC 5280 authentication
  /// leaf KeyUsage (excluding non-repudiation/QES and CA certificates), and
  /// resolves the private key only for the single winning local card identity.
  extension SafariWebExtensionHandler {
    /// Serializes all access to the shared `TKTokenWatcher` under a lock so it
    /// is safely shared across Swift 6 concurrency domains.
    private final class LockedTokenWatcher: @unchecked Sendable {
      private let watcher = OSAllocatedUnfairLock(initialState: TKTokenWatcher())

      func slotName(forTokenID tokenID: String) -> String? {
        watcher.withLock { current in
          current.tokenInfo(forTokenID: tokenID)?.slotName
        }
      }
    }

    private struct DiscoveredCandidate {
      let identity: SecIdentity
      let certificateDER: Data
      let profile: CardKeyProfile?
    }

    internal enum IdentityDiscoveryOutcome {
      case cancelled
      case fallbackToApp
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
      let query: [String: Any] = [
        kSecClass as String: kSecClassIdentity,
        kSecAttrAccessGroup as String: kSecAttrAccessGroupToken as String,
        kSecMatchLimit as String: kSecMatchLimitAll,
        kSecReturnRef as String: true,
        kSecReturnAttributes as String: true,
        kSecUseAuthenticationContext as String: authContext,
      ]
      var rawResult: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &rawResult)
      if status == errSecUserCanceled {
        return .cancelled
      }
      guard status == errSecSuccess, let entries = rawResult as? [[String: Any]], !entries.isEmpty
      else {
        return .fallbackToApp
      }
      var candidates: [WebEidTokenSelector.Candidate] = []
      var discovered: [DiscoveredCandidate?] = []
      for entry in entries {
        guard
          let tokenID = entry[kSecAttrTokenID as String] as? String,
          WebEidTokenSelector.isOwnedTokenID(tokenID)
        else {
          continue
        }
        let inspected = Self.inspectOwnedEntry(entry, tokenID: tokenID)
        candidates.append(inspected.candidate)
        discovered.append(inspected.discovered)
      }
      guard
        case .selected(let index) = WebEidTokenSelector.select(from: candidates),
        let chosen = discovered[index],
        let profile = chosen.profile
      else {
        return .fallbackToApp
      }
      return Self.resolveSelectedPrivateKey(chosen, profile: profile)
    }

    private static func inspectOwnedEntry(
      _ entry: [String: Any],
      tokenID: String
    ) -> (candidate: WebEidTokenSelector.Candidate, discovered: DiscoveredCandidate?) {
      let slotName = Self.tokenWatcher.slotName(forTokenID: tokenID)
      let isPhysicalReader =
        slotName.map { slot in
          CardTransport.transport(forSlotNamed: slot) == .reader
        } ?? false
      guard
        let identityRef = entry[kSecValueRef as String],
        CFGetTypeID(identityRef as CFTypeRef) == SecIdentityGetTypeID()
      else {
        return (Self.unresolvedCandidate(tokenID: tokenID, isPhysicalReader: isPhysicalReader), nil)
      }
      let secIdentity = unsafeDowncast(identityRef as AnyObject, to: SecIdentity.self)
      var certificate: SecCertificate?
      guard SecIdentityCopyCertificate(secIdentity, &certificate) == errSecSuccess, let certificate
      else {
        return (Self.unresolvedCandidate(tokenID: tokenID, isPhysicalReader: isPhysicalReader), nil)
      }
      let certDER = SecCertificateCopyData(certificate) as Data
      guard let facts = CertificateFacts(der: certDER),
        let publicKey = SecCertificateCopyKey(certificate)
      else {
        return (Self.unresolvedCandidate(tokenID: tokenID, isPhysicalReader: isPhysicalReader), nil)
      }
      let profile = CardKeyProfile.resolve(fromPublicKey: publicKey)
      let isAuth = facts.isAuthenticationLeaf && profile != nil
      return (
        WebEidTokenSelector.Candidate(
          tokenID: tokenID,
          hasPhysicalReaderSlot: isPhysicalReader,
          isAuthenticationIdentity: isAuth,
          isUnresolved: false
        ),
        DiscoveredCandidate(identity: secIdentity, certificateDER: certDER, profile: profile)
      )
    }

    private static func unresolvedCandidate(
      tokenID: String,
      isPhysicalReader: Bool
    ) -> WebEidTokenSelector.Candidate {
      WebEidTokenSelector.Candidate(
        tokenID: tokenID,
        hasPhysicalReaderSlot: isPhysicalReader,
        isAuthenticationIdentity: false,
        isUnresolved: true
      )
    }

    private static func resolveSelectedPrivateKey(
      _ chosen: DiscoveredCandidate,
      profile: CardKeyProfile
    ) -> IdentityDiscoveryOutcome {
      var privateKey: SecKey?
      let keyStatus = SecIdentityCopyPrivateKey(chosen.identity, &privateKey)
      if keyStatus == errSecUserCanceled {
        return .cancelled
      }
      guard keyStatus == errSecSuccess, let privateKey else {
        return .fallbackToApp
      }
      return .selected(
        ResolvedTokenIdentity(
          certificateDER: chosen.certificateDER,
          profile: profile,
          privateKey: privateKey
        )
      )
    }
  }

#endif
