// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import SwiftUI

extension CardCredentialsView {
  #if os(iOS)
    private enum SetupScreenLayout {
      static let contentSpacing: CGFloat = 16
      static let horizontalPadding: CGFloat = 16
    }
  #endif

  /// The screen's identity area, by mode.
  @ViewBuilder internal var identityArea: some View {
    switch mode {
    case .holding:
      EmptyView()

    case .readerIdentity:
      readerIdentitySection

    case .remoteOnly:
      remoteReaderSection

    case .identity(let holder):
      CardIdentitySection(holder: holder, onRemove: forgetCurrentIdentity)

    case .setup:
      createIdentitySection
    }
  }

  #if os(iOS)
    /// The setup screen: its three actions centered, failures beneath.
    @ViewBuilder internal var setupActionsScreen: some View {
      VStack(spacing: SetupScreenLayout.contentSpacing) {
        Spacer(minLength: 0)
        SetupActionsView()
        setupFailureContent
        Spacer(minLength: 0)
      }
      .padding(.horizontal, SetupScreenLayout.horizontalPadding)
      .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    /// The failures a setup hold can leave behind.
    @ViewBuilder internal var setupFailureContent: some View {
      #if REFINEID_LOCAL_CARD
        if let failure = primingModel.failure {
          CredentialOutcomeText(message: failure, tone: .failure)
            .accessibilityIdentifier("primeFailureMessage")
        }
      #endif
      if let failure = model.failure {
        CredentialOutcomeText(message: failure, tone: .failure)
      }
    }

    /// The screen's mode content: the regular sections.
    @ViewBuilder internal var navigationModeContent: some View {
      if showsSafariExtensionNotice {
        safariExtensionSection
      }
      #if FEATURE_DOCUMENT_VERIFICATION
        signingSection
      #else
        if signingAvailable || signingBlockedByInitialPin2 {
          signingSection
        }
      #endif
      if mode != .remoteOnly {
        cardSection
      }
    }
  #endif

  /// The screen and its navigation chrome.
  internal var navigationChrome: some View {
    Group {
      #if os(iOS)
        if mode == .setup {
          setupActionsScreen
        } else if mode == .holding {
          NearFieldHoldInstructionView()
        } else {
          modeForm
        }
      #else
        modeForm
      #endif
    }
    #if os(iOS)
      .navigationDestination(item: flowDestination) { destination in
        destinationView(destination)
      }
      .navigationDestination(for: Route.self) { route in
        routeView(route)
      }
      .navigationDestination(isPresented: $isCorrectingCardAccessNumber) {
        routeView(.authenticate)
      }
    #endif
  }

  /// The form for every mode but setup.
  internal var modeForm: some View {
    Form {
      #if os(iOS)
        navigationModeContent
      #else
        if mode != .holding {
          managementSection
        }
      #endif
      identityArea
      if let failure = model.failure, mode != .holding {
        Section {
          CredentialOutcomeText(message: failure, tone: .failure)
        }
      }
    }
    #if os(iOS)
      .listSections(spacing: Self.sectionSpacing)
      .scrollDismissesKeyboard(.interactively)
    #endif
  }

  internal var credentialsForm: some View {
    navigationChrome
      .safeAreaInset(edge: .bottom) {
        #if os(iOS)
          let includesFooter = !demoMode.isEditorPresented
        #else
          let includesFooter = true
        #endif
        if includesFooter {
          let hidesFooter = isCardAccessNumberFieldFocused
          CardSetupFooter(isDemonstration: isDemonstration)
            .opacity(hidesFooter ? 0 : 1)
            .allowsHitTesting(!hidesFooter)
            .accessibilityHidden(hidesFooter)
        }
      }
      .onAppear {
        model.refresh()
        refreshRegistration()
        showStoredCardAccessNumber()
        synchronizeIdentityState()
        #if DEBUG && os(iOS)
          if ProcessInfo.processInfo.arguments.contains("--open-document-signing") {
            transition(.openDocumentSigning)
          }
        #endif
      }
      #if os(iOS)
        .onValueChange(of: organizationCardEnabled) { _ in
          entryKindChangePending = !cardAccessNumberEntry.isEmpty
          cardAccessNumberEntry = ""
          model.invalidateCardStatus()
          refreshRegistration()
          synchronizeIdentityState()
        }
        .task(id: readerHolderReadKey) {
          let holders = await readerModel?.holderNames() ?? []
          guard !Task.isCancelled else { return }
          readerHolders = holders
          #if REFINEID_LOCAL_CARD
            if !holders.isEmpty {
              primingModel.clearFailure()
            }
          #endif
        }
        .modifier(
          SafariWebEidExtensionStatus.Observer(
            eligible: isSafariExtensionGuideEligible,
            status: safariExtensionStatus
          )
        )
      #endif
      .onValueChange(of: hasIdentity) { registered in
        if registered {
          showStoredCardAccessNumber()
          finishBrowserRegistration(succeeded: true)
        } else {
          synchronizeIdentityState()
        }
      }
      .onValueChange(of: model.contents) { _ in
        showStoredCardAccessNumber()
      }
      #if os(iOS)
        .onReceive(
          NotificationCenter.default.publisher(
            for: VirtualIDCardOverlayNotification.editorDidDismiss)
        ) { _ in
          isCardAccessNumberFieldFocused = false
        }
      #endif
      .onValueChange(of: isCardAccessNumberEntryComplete) { complete in
        guard !complete else { return }
        #if os(iOS)
          if isDemonstration {
            demoMode.forgetIdentity()
          }
        #endif
      }
      .onValueChange(of: cardAccessNumberEntry) { entered in
        if entryKindChangePending {
          entryKindChangePending = false
          return
        }
        model.invalidateCardStatus()
        activation = nil
        activationNeeds = nil
        activationPinLengths = nil
        if !entered.isEmpty {
          model.clearFailure()
        }
        #if REFINEID_LOCAL_CARD && os(iOS)
          // Emptied after an organization card's hold, the field held
          // its PIN 1, not the stored access number.
          guard !effectiveOrganizationCardEnabled, primingModel.cardKind != .organization else {
            return
          }
        #endif
        guard entered.isEmpty,
          !isDemonstration,
          model.contents.hasCardAccessNumber
        else { return }
        Task { await model.forgetEverything() }
      }
      .onReceive(
        NotificationCenter.default.publisher(
          for: CardCredentialStore.cardAccessNumberDidInvalidate)
      ) { _ in
        model.refresh()
        cardAccessNumberEntry = ""
        activation = nil
        activationNeeds = nil
        activationPinLengths = nil
        model.invalidateCardStatus()
        isCardAccessNumberFieldFocused = true
      }
  }

  internal func forgetCurrentIdentity() {
    #if os(iOS)
      if isDemonstration {
        demoMode.forgetIdentity()
        clearEntries()
        return
      }
    #endif
    Task {
      await model.forgetEverything()
      registrationReset.toggle()
      isRegistered = false
      synchronizeIdentityState()
      clearEntries()
    }
  }

  #if os(iOS)
    @ViewBuilder
    internal func routeView(_ route: Route) -> some View {
      switch route {
      #if FEATURE_DOCUMENT_VERIFICATION
        case .verifyDocuments:
          VerifyDocumentView()
      #endif

      case .remoteAccess:
        RappPairingView()

      case .authenticate:
        SetupAuthenticationView(
          entry: $cardAccessNumberEntry,
          organizationMode: effectiveOrganizationCardEnabled,
          canStart: canReadIdentityCard
        ) {
          isCardAccessNumberFieldFocused = false
          connectIdentityCard()
        }

      case .signDocuments:
        DocumentSigningView(
          transport: hasReaderIdentity ? .reader : .nearField,
          cardAccessNumber: hasReaderIdentity ? nil : managementCardAccessNumber
        )
      }
    }

    @ViewBuilder
    internal func destinationView(
      _ destination: CardSetupStateMachine.Destination
    ) -> some View {
      switch destination {
      case .activation:
        #if DEBUG
          let _: Void = DebugConsole.emit("navigation-destination: activation")
        #endif
        if let activation, let activationNeeds, let activationPinLengths {
          CardManagementView(
            readerCardIsPresent: false,
            activationRequired: true,
            cardAccessNumber: cardAccessNumberEntry,
            activation: activation,
            activationNeeds: activationNeeds,
            pinLengths: activationPinLengths,
            onActivationSucceeded: activationSucceeded
          )
          .id(CardSetupStateMachine.Destination.activation)
          // Only the bar's back button leaves activation: hiding the
          // system one also disables the edge swipe, which closed the
          // screen by accident mid-entry.
          .navigationBarBackButtonHidden(true)
          .toolbar {
            ToolbarItem(placement: .navigation) {
              Button {
                flowDestination.wrappedValue = nil
              } label: {
                Label("Back", systemImage: "chevron.backward")
              }
              .accessibilityIdentifier("activationBack")
            }
          }
        }

      case .pinManagement:
        #if DEBUG
          let _: Void = DebugConsole.emit("navigation-destination: PIN management")
        #endif
        CardManagementView(
          readerCardIsPresent: hasReaderIdentity,
          activationRequired: false,
          cardAccessNumber: hasReaderIdentity ? nil : managementCardAccessNumber,
          activation: nil,
          activationNeeds: nil,
          pinLengths: hasReaderIdentity ? nil : model.pinLengths,
          onActivationSucceeded: nil
        )
        .id(CardSetupStateMachine.Destination.pinManagement)

      case .signDocuments:
        DocumentSigningView(
          transport: hasReaderIdentity ? .reader : .nearField,
          cardAccessNumber: hasReaderIdentity ? nil : managementCardAccessNumber
        )
        .id(CardSetupStateMachine.Destination.signDocuments)
      }
    }
  #endif
}
