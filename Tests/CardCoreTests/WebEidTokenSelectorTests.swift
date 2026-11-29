// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoTokenKit
import Foundation
import LocalAuthentication
import Security
import Testing

@testable import CardCore

@Suite("Web eID token selector and error disposition")
internal struct WebEidTokenSelectorTests {
  private static let localCardA = CardTokenNamespace.tokenPrefix + "refineid-card-aa0000001"
  private static let localCardB = CardTokenNamespace.tokenPrefix + "refineid-card-bb0000002"
  private static let localCardC = CardTokenNamespace.tokenPrefix + "refineid-card-cc0000003"
  private static let remoteCard = PersistentTokenIdentity.tokenPrefix + "remote-1"

  @Test("Token prefixes end with the CTK colon separator and match credential entry exactly")
  internal func tokenPrefixAndCredentialEntryMatching() {
    #expect(CardTokenNamespace.tokenPrefix.hasSuffix(":"))
    #expect(PersistentTokenIdentity.tokenPrefix.hasSuffix(":"))
    let credentialEntryID =
      CardTokenNamespace.tokenPrefix + DriverConfiguredCredentials.configurationInstanceID
    #expect(!WebEidTokenSelector.isLocalCardTokenID(credentialEntryID))
    #expect(WebEidTokenSelector.isLocalCardTokenID(credentialEntryID + "-card"))
  }

  @Test("Selector filters non-auth roles, foreign providers, duplicates, and unresolved items")
  internal func tokenSelectorFiltersRolesAndUnresolved() {
    let ownLocalAuth = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardA,
      slotTransport: .nonReader,
      isAuthenticationIdentity: true
    )
    let ownLocalSign = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardA,
      slotTransport: .nonReader,
      isAuthenticationIdentity: false
    )
    let ownLocalUnresolved = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardC,
      slotTransport: .nonReader,
      isAuthenticationIdentity: false,
      isUnresolved: true
    )
    let credentialEntry = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + DriverConfiguredCredentials.configurationInstanceID,
      slotTransport: .nonReader,
      isAuthenticationIdentity: true
    )
    let displacedRemote = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + PersistentTokenIdentity.instancePrefix + "old",
      slotTransport: .nonReader,
      isAuthenticationIdentity: true
    )
    let foreign = WebEidTokenSelector.Candidate(
      tokenID: "com.apple.secelemtoken:1",
      slotTransport: .reader,
      isAuthenticationIdentity: true
    )

    #expect(WebEidTokenSelector.select(from: []) == .fallbackToApp)
    #expect(
      WebEidTokenSelector.select(from: [foreign, credentialEntry, displacedRemote])
        == .fallbackToApp
    )
    #expect(WebEidTokenSelector.select(from: [foreign, ownLocalAuth]) == .selected(index: 1))
    #expect(WebEidTokenSelector.select(from: [ownLocalSign, ownLocalAuth]) == .selected(index: 1))
    #expect(WebEidTokenSelector.select(from: [ownLocalAuth, ownLocalAuth]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownLocalSign]) == .fallbackToApp)
    #expect(
      WebEidTokenSelector.select(from: [ownLocalAuth, ownLocalUnresolved]) == .fallbackToApp
    )
    #expect(
      WebEidTokenSelector.select(from: [ownLocalAuth], hasIndeterminateProviderRow: true)
        == .fallbackToApp
    )
  }

  @Test("Selector hands off remote or unknown multi-card tokens and disambiguates readers")
  internal func tokenSelectorDisambiguatesReadersAndRemoteTokens() {
    let ownLocalAuth = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardA,
      slotTransport: .nonReader,
      isAuthenticationIdentity: true
    )
    let ownUnknownTransport = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardC,
      slotTransport: .unknown,
      isAuthenticationIdentity: true
    )
    let ownReader = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardB,
      slotTransport: .reader,
      isAuthenticationIdentity: true
    )
    let ownRapp = WebEidTokenSelector.Candidate(
      tokenID: Self.remoteCard,
      slotTransport: .nonReader,
      isAuthenticationIdentity: true
    )

    #expect(WebEidTokenSelector.select(from: [ownRapp]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownUnknownTransport]) == .selected(index: 0))
    #expect(WebEidTokenSelector.select(from: [ownLocalAuth, ownRapp]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownLocalAuth, ownReader]) == .selected(index: 1))
    #expect(WebEidTokenSelector.select(from: [ownRapp, ownReader]) == .selected(index: 1))
    // Unknown transport on a second local identity prevents preferring the reader.
    #expect(WebEidTokenSelector.select(from: [ownUnknownTransport, ownReader]) == .fallbackToApp)
  }

  @Test("Error disposition classifies Security OSStatus codes")
  internal func errorDispositionClassifiesSecurityCodes() {
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: NSOSStatusErrorDomain,
        code: Int(errSecUserCanceled)
      ) == .userCancelled
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: NSOSStatusErrorDomain,
        code: Int(errSecAuthFailed)
      ) == .nativeFatal
    )
    let fallbackOsStatuses = [
      Int(errSecItemNotFound),
      Int(errSecInteractionNotAllowed),
      Int(errSecUnimplemented),
      Int(errSecMissingEntitlement),
      Int(errSecNotAvailable),
    ]
    for code in fallbackOsStatuses {
      #expect(
        WebEidTokenErrorDisposition.classify(
          domain: NSOSStatusErrorDomain,
          code: code
        ) == .fallbackToApp
      )
    }
  }

  @Test("Error disposition classifies LocalAuthentication codes")
  internal func errorDispositionClassifiesLocalAuthCodes() {
    for code in [
      LAError.userCancel.rawValue,
      LAError.systemCancel.rawValue,
      LAError.appCancel.rawValue,
    ] {
      #expect(
        WebEidTokenErrorDisposition.classify(
          domain: LAError.errorDomain,
          code: code
        ) == .userCancelled
      )
    }
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: LAError.errorDomain,
        code: LAError.notInteractive.rawValue
      ) == .fallbackToApp
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: LAError.errorDomain,
        code: LAError.authenticationFailed.rawValue
      ) == .nativeFatal
    )
  }

  @Test("Error disposition classifies CryptoTokenKit codes")
  internal func errorDispositionClassifiesTokenKitCodes() {
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: TKError.errorDomain,
        code: TKError.Code.canceledByUser.rawValue
      ) == .userCancelled
    )
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: TKError.errorDomain,
        code: TKError.Code.authenticationFailed.rawValue
      ) == .nativeFatal
    )
    let fallbackTokenCodes = [
      TKError.Code.tokenNotFound.rawValue,
      TKError.Code.objectNotFound.rawValue,
      TKError.Code.notImplemented.rawValue,
    ]
    for code in fallbackTokenCodes {
      #expect(
        WebEidTokenErrorDisposition.classify(
          domain: TKError.errorDomain,
          code: code
        ) == .fallbackToApp
      )
    }
    #expect(
      WebEidTokenErrorDisposition.classify(
        domain: TKError.errorDomain,
        code: TKError.Code.corruptedData.rawValue
      ) == .nativeFatal
    )
  }

  @Test("Error disposition walks wrapped NSError chains with explicit security precedence")
  internal func errorDispositionWalksUnderlyingErrorChains() {
    let wrappedCancel = NSError(
      domain: NSOSStatusErrorDomain,
      code: Int(errSecInternalComponent),
      userInfo: [
        NSUnderlyingErrorKey: NSError(
          domain: TKError.errorDomain,
          code: TKError.Code.canceledByUser.rawValue
        )
      ]
    )
    #expect(WebEidTokenErrorDisposition.classify(wrappedCancel) == .userCancelled)

    let wrappedMissing = NSError(
      domain: NSOSStatusErrorDomain,
      code: Int(errSecInternalComponent),
      userInfo: [
        NSUnderlyingErrorKey: NSError(
          domain: TKError.errorDomain,
          code: TKError.Code.tokenNotFound.rawValue
        )
      ]
    )
    #expect(WebEidTokenErrorDisposition.classify(wrappedMissing) == .fallbackToApp)

    // Explicit PIN refusal takes precedence over any cancellation or fallback in the chain.
    let authFailureOverCancel = NSError(
      domain: NSOSStatusErrorDomain,
      code: Int(errSecUserCanceled),
      userInfo: [
        NSMultipleUnderlyingErrorsKey: [
          NSError(
            domain: TKError.errorDomain,
            code: TKError.Code.authenticationFailed.rawValue
          ),
          NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(errSecItemNotFound)
          ),
        ]
      ]
    )
    #expect(WebEidTokenErrorDisposition.classify(authFailureOverCancel) == .nativeFatal)
  }
}
