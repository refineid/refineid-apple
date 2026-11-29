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
      hasPhysicalReaderSlot: false,
      isAuthenticationIdentity: true
    )
    let ownLocalSign = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardA,
      hasPhysicalReaderSlot: false,
      isAuthenticationIdentity: false
    )
    let ownLocalUnresolved = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardC,
      hasPhysicalReaderSlot: false,
      isAuthenticationIdentity: false,
      isUnresolved: true
    )
    let credentialEntry = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + DriverConfiguredCredentials.configurationInstanceID,
      hasPhysicalReaderSlot: false,
      isAuthenticationIdentity: true
    )
    let displacedRemote = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + PersistentTokenIdentity.instancePrefix + "old",
      hasPhysicalReaderSlot: false,
      isAuthenticationIdentity: true
    )
    let foreign = WebEidTokenSelector.Candidate(
      tokenID: "com.apple.secelemtoken:1",
      hasPhysicalReaderSlot: true,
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
  }

  @Test("Selector hands off remote tokens and disambiguates active physical readers")
  internal func tokenSelectorDisambiguatesReadersAndRemoteTokens() {
    let ownLocalAuth = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardA,
      hasPhysicalReaderSlot: false,
      isAuthenticationIdentity: true
    )
    let ownReader = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardB,
      hasPhysicalReaderSlot: true,
      isAuthenticationIdentity: true
    )
    let ownRapp = WebEidTokenSelector.Candidate(
      tokenID: Self.remoteCard,
      hasPhysicalReaderSlot: false,
      isAuthenticationIdentity: true
    )

    #expect(WebEidTokenSelector.select(from: [ownRapp]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownLocalAuth, ownRapp]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownLocalAuth, ownReader]) == .selected(index: 1))
    #expect(WebEidTokenSelector.select(from: [ownRapp, ownReader]) == .selected(index: 1))
  }

  @Test("Error disposition classifies Security and LocalAuthentication codes")
  internal func errorDispositionClassifiesSecurityAndLocalAuthCodes() {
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
    ]
    for code in fallbackOsStatuses {
      #expect(
        WebEidTokenErrorDisposition.classify(
          domain: NSOSStatusErrorDomain,
          code: code
        ) == .fallbackToApp
      )
    }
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
}
