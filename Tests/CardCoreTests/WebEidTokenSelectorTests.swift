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
  private static let maxAllowedChainDepth = 8
  private static let truncatedChainDepth = 9

  private static func classify(_ domain: String, _ code: Int) -> WebEidTokenErrorDisposition {
    WebEidTokenErrorDisposition.classify(domain: domain, code: code)
  }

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
      tokenID: Self.localCardA, slotTransport: .nonReader, isAuthenticationIdentity: true
    )
    let ownLocalSign = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardA, slotTransport: .nonReader, isAuthenticationIdentity: false
    )
    let ownLocalUnresolved = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardC, slotTransport: .nonReader,
      isAuthenticationIdentity: false, isUnresolved: true
    )
    let credentialEntry = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + DriverConfiguredCredentials.configurationInstanceID,
      slotTransport: .nonReader, isAuthenticationIdentity: true
    )
    let displacedRemote = WebEidTokenSelector.Candidate(
      tokenID: CardTokenNamespace.tokenPrefix + PersistentTokenIdentity.instancePrefix + "old",
      slotTransport: .nonReader, isAuthenticationIdentity: true
    )
    let foreign = WebEidTokenSelector.Candidate(
      tokenID: "com.apple.secelemtoken:1", slotTransport: .reader, isAuthenticationIdentity: true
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
      tokenID: Self.localCardA, slotTransport: .nonReader, isAuthenticationIdentity: true
    )
    let ownUnknownTransport = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardC, slotTransport: .unknown, isAuthenticationIdentity: true
    )
    let ownReader = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardB, slotTransport: .reader, isAuthenticationIdentity: true
    )
    let ownSecondReader = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardC, slotTransport: .reader, isAuthenticationIdentity: true
    )
    let ownRapp = WebEidTokenSelector.Candidate(
      tokenID: Self.remoteCard, slotTransport: .nonReader, isAuthenticationIdentity: true
    )
    let ownLocalUnresolved = WebEidTokenSelector.Candidate(
      tokenID: Self.localCardC, slotTransport: .nonReader,
      isAuthenticationIdentity: false, isUnresolved: true
    )

    #expect(WebEidTokenSelector.select(from: [ownRapp]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownUnknownTransport]) == .selected(index: 0))
    #expect(WebEidTokenSelector.select(from: [ownLocalAuth, ownRapp]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownLocalAuth, ownReader]) == .selected(index: 1))
    #expect(WebEidTokenSelector.select(from: [ownRapp, ownReader]) == .selected(index: 1))
    #expect(WebEidTokenSelector.select(from: [ownReader, ownSecondReader]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownUnknownTransport, ownReader]) == .fallbackToApp)
    #expect(WebEidTokenSelector.select(from: [ownReader, ownLocalUnresolved]) == .fallbackToApp)
  }

  @Test("Error disposition classifies Security, LocalAuthentication, and CryptoTokenKit codes")
  internal func errorDispositionClassifiesPlatformCodes() {
    #expect(Self.classify(NSOSStatusErrorDomain, Int(errSecUserCanceled)) == .userCancelled)
    #expect(Self.classify(NSOSStatusErrorDomain, Int(errSecAuthFailed)) == .nativeFatal)
    let fallbackOsStatuses = [
      Int(errSecItemNotFound), Int(errSecInteractionNotAllowed), Int(errSecUnimplemented),
      Int(errSecMissingEntitlement), Int(errSecNotAvailable),
    ]
    for code in fallbackOsStatuses {
      #expect(Self.classify(NSOSStatusErrorDomain, code) == .fallbackToApp)
    }

    let cancelCodes = [
      LAError.userCancel.rawValue,
      LAError.systemCancel.rawValue,
      LAError.appCancel.rawValue,
    ]
    for code in cancelCodes {
      #expect(Self.classify(LAError.errorDomain, code) == .userCancelled)
    }
    #expect(Self.classify(LAError.errorDomain, LAError.notInteractive.rawValue) == .fallbackToApp)
    #expect(
      Self.classify(LAError.errorDomain, LAError.authenticationFailed.rawValue) == .nativeFatal
    )

    let tkDomain = TKError.errorDomain
    #expect(Self.classify(tkDomain, TKError.Code.canceledByUser.rawValue) == .userCancelled)
    #expect(Self.classify(tkDomain, TKError.Code.authenticationFailed.rawValue) == .nativeFatal)
    #expect(Self.classify(tkDomain, TKError.Code.corruptedData.rawValue) == .nativeFatal)
    #expect(Self.classify(tkDomain, TKError.Code.communicationError.rawValue) == .nativeFatal)
    for code in [
      TKError.Code.tokenNotFound.rawValue,
      TKError.Code.objectNotFound.rawValue,
      TKError.Code.notImplemented.rawValue,
    ] {
      #expect(Self.classify(TKError.errorDomain, code) == .fallbackToApp)
    }
  }

  @Test("Error disposition walks wrapped NSError chains with explicit security precedence")
  internal func errorDispositionWalksUnderlyingErrorChains() {
    let wrappedCancel = NSError(
      domain: NSOSStatusErrorDomain,
      code: Int(errSecInternalComponent),
      userInfo: [
        NSUnderlyingErrorKey: NSError(
          domain: TKError.errorDomain, code: TKError.Code.canceledByUser.rawValue
        )
      ]
    )
    #expect(WebEidTokenErrorDisposition.classify(wrappedCancel) == .userCancelled)

    let wrappedMissing = NSError(
      domain: NSOSStatusErrorDomain,
      code: Int(errSecInternalComponent),
      userInfo: [
        NSUnderlyingErrorKey: NSError(
          domain: TKError.errorDomain, code: TKError.Code.tokenNotFound.rawValue
        )
      ]
    )
    #expect(WebEidTokenErrorDisposition.classify(wrappedMissing) == .fallbackToApp)

    let authFailureOverCancel = NSError(
      domain: NSOSStatusErrorDomain,
      code: Int(errSecUserCanceled),
      userInfo: [
        NSMultipleUnderlyingErrorsKey: [
          NSError(domain: TKError.errorDomain, code: TKError.Code.authenticationFailed.rawValue),
          NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound)),
        ]
      ]
    )
    #expect(WebEidTokenErrorDisposition.classify(authFailureOverCancel) == .nativeFatal)
    let corruptedInsideRecoverable = NSError(
      domain: TKError.errorDomain,
      code: TKError.Code.tokenNotFound.rawValue,
      userInfo: [
        NSUnderlyingErrorKey: NSError(
          domain: TKError.errorDomain, code: TKError.Code.corruptedData.rawValue
        )
      ]
    )
    #expect(WebEidTokenErrorDisposition.classify(corruptedInsideRecoverable) == .nativeFatal)
  }

  @Test("Error disposition fails closed on internal, unknown, out-of-range, and truncated chains")
  internal func errorDispositionFailsClosedOnUnknownOutOfRangeAndDeepChains() {
    #expect(Self.classify(NSOSStatusErrorDomain, Int(errSecInternalComponent)) == .nativeFatal)
    #expect(Self.classify("fi.refineid.test.unknown", 1) == .nativeFatal)
    #expect(Self.classify(NSOSStatusErrorDomain, Int.max) == .nativeFatal)

    var atLimit = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound))
    for _ in 0..<Self.maxAllowedChainDepth {
      atLimit = NSError(
        domain: NSOSStatusErrorDomain,
        code: Int(errSecInternalComponent),
        userInfo: [NSUnderlyingErrorKey: atLimit]
      )
    }
    #expect(WebEidTokenErrorDisposition.classify(atLimit) == .fallbackToApp)

    var truncated = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound))
    for _ in 0..<Self.truncatedChainDepth {
      truncated = NSError(
        domain: NSOSStatusErrorDomain,
        code: Int(errSecInternalComponent),
        userInfo: [NSUnderlyingErrorKey: truncated]
      )
    }
    #expect(WebEidTokenErrorDisposition.classify(truncated) == .nativeFatal)
  }
}
