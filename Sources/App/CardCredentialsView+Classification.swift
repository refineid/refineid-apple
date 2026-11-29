// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import SwiftUI

extension CardCredentialsView {
  // MARK: Functions

  /// Puts a stored card access number back in its field.
  internal func showStoredCardAccessNumber() {
    #if os(iOS)
      if isDemonstration {
        guard cardAccessNumberEntry.isEmpty else { return }
        cardAccessNumberEntry = demoMode.displayedCardAccessNumber ?? ""
        return
      }
    #endif
    #if os(iOS)
      guard !effectiveOrganizationCardEnabled else { return }
    #endif
    guard cardAccessNumberEntry.isEmpty, let stored = model.storedCardAccessNumber else {
      return
    }
    cardAccessNumberEntry = stored
  }

  /// Reads the persistent registration state, on the platform that has it.
  internal func refreshRegistration() {
    #if REFINEID_LOCAL_CARD && os(iOS)
      isRegistered = CardRegistrationSections.hasRegisteredIdentity
      hasPrimedEstonianCard = PrimeStore.storedIdentities().contains { identity in
        identity.cardNumbering == .estonian2018 || identity.cardNumbering == .estonian2025
      }
    #endif
  }

  /// One side-effect-free NFC snapshot decides activation, recovery, and the
  /// healthy path before PIN management opens.
  internal func classifyIdentityCard(for purpose: CardConnectionPurpose) {
    guard isCardAccessNumberEntryComplete, !model.isConnecting else { return }
    guard transition(.startManagementClassification) else { return }
    let entered = cardAccessNumberEntry
    activation = nil
    activationNeeds = nil
    activationPinLengths = nil
    isCardAccessNumberFieldFocused = false
    Task {
      await processClassification(entered: entered, purpose: purpose)
    }
  }

  private func processClassification(
    entered: String,
    purpose: CardConnectionPurpose
  ) async {
    guard let result = await model.connect(cardAccessNumber: entered) else {
      transition(.classificationFailed)
      return
    }
    guard entered == cardAccessNumberEntry else {
      model.invalidateCardStatus()
      transition(.classificationFailed)
      return
    }
    handleClassificationResult(result, entered: entered, purpose: purpose)
  }

  private func handleClassificationResult(
    _ result: CardCredentialsModel.ConnectionResult,
    entered: String,
    purpose: CardConnectionPurpose
  ) {
    switch result {
    case .activated:
      handleActivated(entered: entered, purpose: purpose)

    case .activationRequired(let activation, let needs, let pinLengths):
      handleActivationRequired(
        entered: entered,
        activation: activation,
        needs: needs,
        pinLengths: pinLengths)

    case .wrongCardAccessNumber:
      handleWrongCardAccessNumber()

    case .failed:
      transition(.classificationFailed)
    }
  }

  private func handleActivated(entered: String, purpose _: CardConnectionPurpose) {
    if !isDemonstration, !model.saveCardAccessNumber(entered) {
      cardAccessNumberEntry = ""
      isCardAccessNumberFieldFocused = true
      transition(.classificationFailed)
      return
    }
    if retryHealth.recovery != nil {
      transition(.classificationRecoveryRequired)
      return
    }
    transition(.classificationActivated)
  }

  private func handleActivationRequired(
    entered: String,
    activation: ActivationClassification,
    needs: CardActivationNeeds,
    pinLengths: CardPinLengths
  ) {
    if !isDemonstration, !model.saveCardAccessNumber(entered) {
      cardAccessNumberEntry = ""
      isCardAccessNumberFieldFocused = true
      transition(.classificationFailed)
      return
    }
    self.activation = activation
    activationNeeds = needs
    activationPinLengths = pinLengths
    transition(.classificationActivationRequired)
  }

  private func handleWrongCardAccessNumber() {
    if !isDemonstration {
      model.forgetCardAccessNumber()
      if hasIdentity {
        Task { await model.forgetEverythingAfterCardMismatch() }
      }
    }
    cardAccessNumberEntry = ""
    isCardAccessNumberFieldFocused = true
    transition(.classificationWrongCardAccessNumber)
  }

  /// Activation succeeded on the card; updates state and dismisses the form.
  internal func activationSucceeded() {
    activation = nil
    activationNeeds = nil
    activationPinLengths = nil
    if isDemonstration {
      showStoredCardAccessNumber()
      transition(.activationSucceeded)
      return
    }
    if !model.saveCardAccessNumber(cardAccessNumberEntry) {
      cardAccessNumberEntry = ""
      isCardAccessNumberFieldFocused = true
    }
    transition(.activationSucceeded)
  }

  /// Persistent identity is an input event, never an alternate navigation
  /// branch outside the reducer.
  internal func synchronizeIdentityState() {
    if hasIdentity, flowState == .home {
      transition(.identityLoaded)
    } else if !hasIdentity, flowState == .identityHome {
      transition(.identityForgotten)
    }
  }

  /// Completes registration from the operation result instead of waiting for
  /// SwiftUI to observe a separate identity mutation.
  internal func finishBrowserRegistration(succeeded: Bool) {
    if flowState == .registeringBrowser {
      transition(succeeded ? .registrationSucceeded : .registrationFailed)
    } else if succeeded {
      synchronizeIdentityState()
    }
  }

  @discardableResult
  internal func transition(_ event: CardSetupStateMachine.Event) -> Bool {
    switch CardSetupStateMachine.reduce(state: flowState, event: event) {
    case .transitioned(let target):
      flowState = target
      return true

    case .rejected:
      return false
    }
  }

  /// The access number a registration hold should prove.
  @MainActor
  internal func registrationCardAccessNumber() -> String? {
    if isCardAccessNumberEntryComplete { return cardAccessNumberEntry }
    return CardCredentialStore.displayedCardAccessNumber()
  }

  /// Commits the access number at the device boundary, once proved.
  internal func storeProvenCardAccessNumber(_ digits: String) -> Bool {
    #if os(iOS)
      if isDemonstration { return demoMode.hasValidatedConnection }
    #endif
    return model.saveCardAccessNumber(digits)
  }

  /// Sets the identity up in one hold.
  ///
  /// The selected card kind binds the entry to CAN or PIN 1 before NFC opens.
  internal func connectIdentityCard() {
    #if os(iOS)
      let ready = canReadIdentityCard
    #else
      let ready = isCardAccessNumberEntryComplete
    #endif
    guard ready else {
      #if DEBUG
        DebugConsole.emit("connectIdentityCard: guard failed, entry incomplete")
      #endif
      return
    }
    #if REFINEID_LOCAL_CARD && os(iOS)
      guard let entry = takeSetupEntry() else { return }
    #endif
    if flowState != .home {
      flowState = .home
    }
    guard transition(.startBrowserClassification) else {
      #if DEBUG
        DebugConsole.emit("connectIdentityCard: transition rejected from flowState=\(flowState)")
      #endif
      return
    }
    activation = nil
    activationNeeds = nil
    activationPinLengths = nil
    isCardAccessNumberFieldFocused = false
    model.clearFailure()
    model.invalidateCardStatus()
    Task { @MainActor in
      #if REFINEID_LOCAL_CARD && os(iOS)
        let succeeded = await CardRegistrationSections.registerIdentity(
          entry: entry,
          model: primingModel,
          commit: IdentityCommitments(storeCardAccessNumber: storeProvenCardAccessNumber) {
            isRegistered = true
          })
        finishIdentitySetup(succeeded: succeeded)
      #else
        transition(.classificationFailed)
      #endif
    }
  }

  /// Routes the one hold's outcome, reading what the card said.
  @MainActor
  internal func finishIdentitySetup(succeeded: Bool) {
    #if REFINEID_LOCAL_CARD && os(iOS)
      retryHealth.update(primingModel.credentialReport)
      if primingModel.cardKind == .organization {
        // The entry was the organization card's PIN 1: it leaves the
        // field as soon as the hold that spent it has ended.
        cardAccessNumberEntry = ""
      }
      guard !succeeded else {
        if retryHealth.recovery != nil {
          transition(.classificationRecoveryRequired)
          return
        }
        transition(.classificationActivated)
        finishBrowserRegistration(succeeded: true)
        return
      }
      switch primingModel.refusal {
      case .wrongCardAccessNumber:
        Task { @MainActor in
          if !isDemonstration {
            model.forgetCardAccessNumber()
            if hasIdentity {
              await model.forgetEverythingAfterCardMismatch()
            }
          }
          cardAccessNumberEntry = ""
          isCardAccessNumberFieldFocused = true
          transition(.classificationWrongCardAccessNumber)
          isCorrectingCardAccessNumber = true
        }

      case .activationRequired(let activation, let needs, let pinLengths):
        guard isDemonstration || model.contents.hasCardAccessNumber else {
          cardAccessNumberEntry = ""
          isCardAccessNumberFieldFocused = true
          transition(.classificationFailed)
          return
        }
        self.activation = activation
        activationNeeds = needs
        activationPinLengths = pinLengths
        transition(.classificationActivationRequired)

      case .secureChannelTimedOut, nil:
        transition(.classificationFailed)
      }
    #endif
  }

  #if REFINEID_LOCAL_CARD && os(iOS)
    /// Binds the entry to the selected kind before opening NFC.
    private func takeSetupEntry() -> CardPriming.SetupEntry? {
      CardPriming.SetupEntry(digits: cardAccessNumberEntry, kind: OrganizationCardStore.kind())
    }
  #endif

  /// A live reader identity opens management directly: its card is already present.
  internal func openCardManagement() {
    if hasReaderIdentity {
      synchronizeIdentityState()
      transition(.openVerifiedManagement)
      return
    }
    guard isCardAccessNumberEntryComplete, !model.isConnecting else { return }
    synchronizeIdentityState()
    if let activationNeeds, activationNeeds.any {
      transition(.openKnownActivation)
    } else if model.hasVerifiedCardStatus {
      transition(.openVerifiedManagement)
    } else {
      classifyIdentityCard(for: .pinManagement)
    }
  }

  /// Empties the field once it has nothing left to describe.
  internal func clearEntries() {
    cardAccessNumberEntry = ""
    isCardAccessNumberFieldFocused = false
  }
}
