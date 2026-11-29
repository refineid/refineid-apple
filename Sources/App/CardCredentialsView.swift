// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import SwiftUI

/// Setting the card up: the access number and the hold that registers the
/// card for Safari.
///
/// A personal card's setup takes no PIN: PIN 1 is asked for when the
/// card first signs and is held only in memory (RAPP v26.11.8 §11 item
/// 2). Organization mode asks for PIN 1 by name; that credential opens
/// the setup hold's PACE and is spent there.
///
/// This is the screen that matters, so it is the one the app opens on.
/// Development builds keep technical state behind the Diagnostics row.
///
/// The access number and the action it enables form one operation;
/// starting over is the explicit forget action below.
///
/// Every control a test drives carries an accessibility identifier, and
/// the register of them is `UITestIdentifiers` in `Tests/RefineIDUITests`.
/// Identifiers rather than labels, because a label is localized: a device
/// set to Finnish would otherwise fail every query for a reason that has
/// nothing to do with the card. They cost nothing at runtime and they are
/// what VoiceOver already wants.
internal struct CardCredentialsView: View {
  // MARK: Nested Types

  internal enum CardConnectionPurpose: Sendable {
    case pinManagement
  }

  /// The badges and buttons the rows share.
  internal enum Layout {
    internal static let cacheButtonHorizontalPadding: CGFloat = 12
    internal static let cacheButtonVerticalPadding: CGFloat = 6
    internal static let cacheButtonCornerRadius: CGFloat = 8
    internal static let connectedBadgeHorizontalPadding: CGFloat = 8
    internal static let connectedBadgeVerticalPadding: CGFloat = 3
    internal static let connectedBadgeOpacity = 0.15
  }

  // MARK: Static Properties

  internal static let sectionSpacing: CGFloat = 24

  /// Between a borrowed person and the control that drops them.
  internal static let holderActionSpacing: CGFloat = 12

  // MARK: Static Computed Properties

  #if FEATURE_DOCUMENT_VERIFICATION
    /// The seal drawn beside document verification.
    ///
    /// A symbol added after the system running this build resolves to
    /// nothing and leaves the row without its mark, so the newer name is
    /// used only where it exists.
    internal static var verificationSymbolName: String {
      #if os(iOS)
        UIImage(systemName: "checkmark.seal.text.page") != nil
          ? "checkmark.seal.text.page" : "checkmark.seal"
      #else
        "checkmark.seal.text.page"
      #endif
    }
  #endif

  // MARK: SwiftUI Properties

  // swiftlint:disable private_swiftui_state
  @StateObject internal var model = CardCredentialsModel()
  @ObservedObject internal var retryHealth = CredentialRetryHealth.shared
  #if os(iOS)
    @ObservedObject internal var demoMode = DemoMode.shared
  #endif
  @State internal var cardAccessNumberEntry = ""

  @State internal var entryKindChangePending = false
  @State internal var registrationReset = false
  @State internal var isRegistered = false
  @State internal var hasPrimedEstonianCard = false
  @State internal var activation: ActivationClassification?
  @State internal var activationNeeds: CardActivationNeeds?
  @State internal var activationPinLengths: CardPinLengths?
  @State internal var flowState = CardSetupStateMachine.initialState
  @FocusState internal var isCardAccessNumberFieldFocused: Bool

  #if REFINEID_LOCAL_CARD && os(iOS)
    /// The priming model lives here, above everything a hold hides.
    @StateObject internal var primingModel = CardPrimingModel()
    @ObservedObject internal var phoneRelay = PhonePersistentTokenRelay.shared
  #endif

  #if os(iOS)
    @State internal var isCorrectingCardAccessNumber = false

    @AppStorage(OrganizationCardStore.key)
    internal var organizationCardEnabled = false

    /// The stored switch under this build's support: a build without
    /// organization-card support shows the personal-card entry even
    /// when an earlier build stored the switch on.
    internal var effectiveOrganizationCardEnabled: Bool {
      organizationCardEnabled && OrganizationCardSupport.isEnabled
    }

    /// The holder names read from the live reader tokens.
    @State internal var readerHolders: [String] = []

    /// Pairing model that drives inline pairing on both iPad and iPhone.
    @StateObject internal var pairingModel = RappPairingModel()

    /// The Remote Access toggle, synced with the persisted holder choice.
    @State internal var remoteAccessEnabled = false

    /// The enable flow in flight, abandoned when the toggle flips back.
    @State internal var remoteAccessFlowID: UUID?

    /// Whether the access-denied redirect is on screen.
    @State internal var showingLocalNetworkDenied = false

  #endif
  // swiftlint:enable private_swiftui_state

  // MARK: Properties

  #if os(iOS)
    /// Live reader identities, when an iOS root provides them.
    internal let readerModel: ReaderIdentityModeModel?

    /// The requester's view of the selected remote card.
    internal let remoteModel: RemoteCardModel
  #endif

  // MARK: Computed Properties

  /// The complete visible CAN handed to signing and PIN management.
  ///
  /// These routes can establish and verify their own card session, so they
  /// become available at a personal card's six digits without requiring
  /// an earlier NFC read.
  internal var managementCardAccessNumber: String? {
    #if os(iOS)
      guard !effectiveOrganizationCardEnabled else { return nil }
    #endif
    return isCardAccessNumberEntryComplete ? cardAccessNumberEntry : nil
  }

  /// The point at which operations using the printed card number can be
  /// offered: a personal card's six digits.
  internal var isCardAccessNumberEntryComplete: Bool {
    cardAccessNumberEntry.count == CardAccessNumber.digitCount
  }

  /// Whether the entry is valid for the kind selected in Settings.
  internal var isSetupEntryComplete: Bool {
    #if REFINEID_LOCAL_CARD
      return CardPriming.SetupEntry(
        digits: cardAccessNumberEntry, kind: OrganizationCardStore.kind()) != nil
    #else
      return false
    #endif
  }

  /// Disclosure follows a validated connection, never digit count alone.
  internal var hasConfiguredCard: Bool {
    #if os(iOS)
      if isDemonstration {
        return demoMode.hasValidatedConnection
      }
    #endif
    return model.contents.hasCardAccessNumber
  }

  /// Whether this launch routes every card and device effect to a virtual card.
  ///
  /// Every branch below that reads it stays inside the process-scoped virtual
  /// environment and does not touch physical I/O, Keychain, or token state.
  internal var isDemonstration: Bool {
    #if os(iOS)
      return demoMode.isActive
    #else
      return false
    #endif
  }

  /// The holder of the complete identity to show instead of a setup form.
  ///
  /// A demonstration answers from ``DemoMode``, which holds its identity
  /// for the process and writes nothing; everything else answers from
  /// what the device actually registered. A registration that cannot name
  /// its holder is incomplete and must never render as a finished identity.
  internal var identityHolder: String? {
    #if os(iOS)
      if isDemonstration {
        return demoMode.hasIdentity ? demoMode.holderName : nil
      }
    #endif
    guard isRegistered else { return nil }
    #if REFINEID_LOCAL_CARD && os(iOS)
      return PhoneCardPrime.holderName
    #else
      return PrimeStore.primedHolderNames().first
    #endif
  }

  /// Whether there is a complete, displayable identity.
  internal var hasIdentity: Bool {
    identityHolder != nil
  }

  /// Whether a card is being held against the phone right now.
  ///
  /// Read from the model the parent owns, so it cannot be stranded by
  /// the very views a hold hides.
  internal var isHolding: Bool {
    #if REFINEID_LOCAL_CARD && os(iOS)
      return model.isConnecting || primingModel.isRunning || demoMode.isHolding
    #else
      return false
    #endif
  }

  /// Whether this device has an antenna to set an identity with.
  ///
  /// An iPad has none, and runs the same binary as an iPhone. Offering
  /// it a card setup it can never finish -- two fields to fill and a
  /// button that only ever stays grey -- describes the app as broken
  /// rather than the device as different. A demonstration fakes the
  /// antenna, never the device class.
  internal var offersNearField: Bool {
    #if REFINEID_LOCAL_CARD && os(iOS)
      return primingModel.allowsNearField
        || (isDemonstration && DemoMode.offersNearField)
    #elseif os(iOS)
      // A build without the local card path has no way to reach a card of
      // its own: an iPad has no antenna and no reader to attach one to.
      return false
    #else
      return true
    #endif
  }

  /// Whether a connected reader's card still requires activation.
  private var readerActivationRequired: Bool {
    #if os(iOS)
      return readerModel?.hasActivationRequiredCard ?? false
    #else
      return false
    #endif
  }

  /// Whether an activated reader-backed identity is live.
  internal var hasReaderIdentity: Bool {
    #if os(iOS)
      return (readerModel?.isActive ?? false) && !readerActivationRequired
    #else
      return false
    #endif
  }

  /// The access number must be proved before minting starts.
  internal var canPrepareIdentity: Bool {
    #if os(iOS)
      if isDemonstration {
        return demoMode.hasValidatedConnection
      }
    #endif
    return model.contents.hasCardAccessNumber
  }

  #if os(iOS)
    /// Whether local card signing is blocked until EstEID 2025's initial
    /// PIN 2 is changed (`GED24035_015` sections 3.1, 7.8.1 and 8.3.4).
    internal var signingBlockedByInitialPin2: Bool {
      Self.isSigningBlockedByInitialPin2(
        hasLocalIdentity: hasIdentity || hasReaderIdentity,
        usesRemoteSigning: DocumentSigner.usesRappSigning,
        pin2RequiresChangeBeforeSigning: retryHealth.pin2RequiresChangeBeforeSigning
      )
    }

    /// Whether a qualified signature can start right now.
    internal var signingAvailable: Bool {
      Self.isSigningAvailable(
        hasLocalIdentity: hasIdentity || hasReaderIdentity,
        hasRemoteSigningIdentity: hasRemoteSigningIdentity,
        usesRemoteSigning: DocumentSigner.usesRappSigning,
        pin2RequiresChangeBeforeSigning: retryHealth.pin2RequiresChangeBeforeSigning
      )
    }

    /// Whether a paired phone has already named a person to sign as.
    private var hasRemoteSigningIdentity: Bool {
      remoteModel.holder != nil
        && PersistentTokenRegistry.shared.holderLine != nil
    }

    /// Whether the credential management route can be taken right now.
    internal var managementAvailable: Bool {
      (isCardAccessNumberEntryComplete || hasReaderIdentity)
        && !model.isConnecting
    }

    /// Whether Read Identity Card can start the NFC hold that primes the card.
    internal var canReadIdentityCard: Bool {
      guard
        isSetupEntryComplete,
        !model.isConnecting
      else { return false }
      #if REFINEID_LOCAL_CARD
        if primingModel.isRunning { return false }
      #endif
      return true
    }

    /// Whether the remote card route can be taken right now.
    internal var remoteCardAvailable: Bool {
      if !offersNearField { return true }
      return hasIdentity || hasReaderIdentity
    }

    /// Changes whenever the identities rendered by the reader rows change.
    internal var readerHolderReadKey: [String] {
      readerModel?.holderReadKey ?? []
    }
  #endif

  /// SwiftUI navigation is a projection of the formal flow state.
  internal var flowDestination: Binding<CardSetupStateMachine.Destination?> {
    Binding(
      get: { flowState.destination },
      set: { destination in
        guard destination == nil, flowState.destination != nil else { return }
        transition(.destinationDismissed)
      }
    )
  }

  // MARK: Content Properties

  internal var body: some View {
    #if os(iOS)
      if readerActivationRequired {
        CardManagementView(
          readerCardIsPresent: true,
          activationRequired: true,
          cardAccessNumber: nil
        )
      } else {
        credentialsForm
      }
    #else
      credentialsForm
    #endif
  }

  // MARK: Lifecycle

  #if os(iOS)
    internal init(
      readerModel: ReaderIdentityModeModel?,
      remoteModel: RemoteCardModel
    ) {
      self.readerModel = readerModel
      self.remoteModel = remoteModel
    }

    // MARK: Static Functions

    internal static func isSigningBlockedByInitialPin2(
      hasLocalIdentity: Bool,
      usesRemoteSigning: Bool,
      pin2RequiresChangeBeforeSigning: Bool
    ) -> Bool {
      !usesRemoteSigning && hasLocalIdentity && pin2RequiresChangeBeforeSigning
    }

    internal static func isSigningAvailable(
      hasLocalIdentity: Bool,
      hasRemoteSigningIdentity: Bool,
      usesRemoteSigning: Bool,
      pin2RequiresChangeBeforeSigning: Bool
    ) -> Bool {
      if usesRemoteSigning {
        return hasRemoteSigningIdentity
      }
      if hasLocalIdentity {
        return !pin2RequiresChangeBeforeSigning
      }
      return hasRemoteSigningIdentity
    }
  #endif
}
