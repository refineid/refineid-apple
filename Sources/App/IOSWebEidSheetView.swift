// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import SwiftUI

  /// Interactive iOS sheet for completing a Web eID authentication, certificate
  /// lookup, or qualified signature requested by Mobile Safari over NFC or an
  /// attached smart-card reader.
  internal struct IOSWebEidSheetView: View {
    // MARK: Properties

    @Environment(\.scenePhase)
    private var scenePhase

    @ObservedObject internal var coordinator: IOSWebEidCoordinator

    @State private var enteredPin = ""
    @State private var enteredCan = ""
    @State private var selectedTransport = CardMaintenance.preferredTransport

    // MARK: Computed Properties

    internal var body: some View {
      NavigationStack {
        content
          .navigationBarTitleDisplayMode(.inline)
          .toolbar { toolbarContent }
      }
      .interactiveDismissDisabled(coordinator.isBusy)
      .onAppear { syncTransportSelection() }
      .onDisappear { clearSecrets() }
      .onValueChange(of: scenePhase) { phase in
        if phase != .active {
          clearSecrets()
        } else {
          syncTransportSelection()
        }
      }
      .onChange(of: coordinator.phase) { previous, updated in
        handlePhaseChange(from: previous, to: updated)
      }
    }

    @ViewBuilder private var content: some View {
      switch coordinator.phase {
      case .idle:
        EmptyView()

      case .prompting(let session):
        promptForm(session)
          .navigationTitle(WebEidLabels.dialogTitle(for: session.request.command))

      case .blockingNotice(let origin, let title, let message):
        IOSWebEidStatusView(
          symbol: "exclamationmark.triangle.fill",
          tint: .orange,
          heading: title,
          origin: origin,
          detail: message,
          buttonTitle: String(localized: "OK")
        ) {
          clearSecrets()
          coordinator.handleSheetDismissed()
        }
        .navigationTitle(title)

      case .completed(let origin, let title):
        IOSWebEidStatusView(
          symbol: "checkmark.circle.fill",
          tint: .green,
          heading: title,
          origin: origin,
          detail: String(localized: "Return to Safari to continue."),
          buttonTitle: String(localized: "Done")
        ) {
          clearSecrets()
          coordinator.handleSheetDismissed()
        }
        .navigationTitle(title)
      }
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
      if case .prompting(let session) = coordinator.phase {
        ToolbarItem(placement: .cancellationAction) {
          Button(String(localized: "Cancel")) {
            clearSecrets()
            coordinator.cancel()
          }
          .disabled(session.isBusy)
          .accessibilityIdentifier("webEidCancel")
        }
      }
    }

    // MARK: Functions

    private func promptForm(_ session: IOSWebEidCoordinator.ActiveSession) -> some View {
      let role = WebEidLabels.requiredRole(for: session.request.command)
      let limits = role.map { PinEntryLimits(session.pinLengths, role: $0) }
      let needsCan =
        selectedTransport == .nearField && session.requiresCardAccessNumberEntry
      let canValid = !needsCan || CardAccessNumber(digits: enteredCan) != nil
      let pinValid = limits.map { $0.accepts(enteredPin) } ?? true

      return Form {
        Section {
          LabeledContent(
            String(localized: "Website"),
            value: WebEidLabels.originText(for: session.request.command)
          )
        }
        transportSection(isBusy: session.isBusy)
        if needsCan {
          canEntrySection(isBusy: session.isBusy)
        }
        if let role, let limits {
          pinEntrySection(role: role, limits: limits, session: session)
        }
        if let retryMessage = session.retryMessage {
          Section {
            CredentialOutcomeText(message: retryMessage, tone: .failure)
              .accessibilityIdentifier("webEidRetryMessage")
          }
        }
        confirmSection(
          session: session,
          role: role,
          needsCan: needsCan,
          canSubmit: !session.isBusy && pinValid && canValid
        )
      }
    }

    @ViewBuilder
    private func transportSection(isBusy: Bool) -> some View {
      if CardMaintenance.availableTransports.count > 1 {
        Section {
          Picker(String(localized: "Connection"), selection: $selectedTransport) {
            ForEach(CardMaintenance.availableTransports, id: \.self) { transport in
              Text(transport.name).tag(transport)
            }
          }
          .pickerStyle(.segmented)
          .disabled(isBusy)
        }
      }
    }

    private func canEntrySection(isBusy: Bool) -> some View {
      Section {
        SecureField(
          String(localized: "Card Access Number (CAN)"),
          text: Binding(
            get: { enteredCan },
            set: { enteredCan = LimitedDigits.cardAccessNumber($0) }
          )
        )
        .keyboardType(.numberPad)
        .textContentType(.none)
        .disabled(isBusy)
        .accessibilityIdentifier("webEidCanField")
      } footer: {
        Text("Enter the 6-digit number printed on the front of your card.")
      }
    }

    private func pinEntrySection(
      role: CredentialRole,
      limits: PinEntryLimits,
      session: IOSWebEidCoordinator.ActiveSession
    ) -> some View {
      Section {
        SecureField(
          WebEidLabels.pinFieldPlaceholder(for: role, numbering: session.numbering),
          text: Binding(
            get: { enteredPin },
            set: { enteredPin = limits.limited($0) }
          )
        )
        .keyboardType(.numberPad)
        .textContentType(.none)
        .disabled(session.isBusy)
        .accessibilityIdentifier("webEidPinField")
      } header: {
        Text(WebEidLabels.pinPromptTitle(for: role, numbering: session.numbering))
      }
    }

    private func confirmSection(
      session: IOSWebEidCoordinator.ActiveSession,
      role: CredentialRole?,
      needsCan: Bool,
      canSubmit: Bool
    ) -> some View {
      Section {
        Button {
          submitAction(role: role, needsCan: needsCan)
        } label: {
          HStack {
            Spacer()
            if session.isBusy {
              ProgressView()
            } else {
              Text(WebEidLabels.confirmTitle(for: session.request.command))
                .fontWeight(.semibold)
            }
            Spacer()
          }
        }
        .disabled(!canSubmit)
        .accessibilityIdentifier("webEidConfirm")
      } footer: {
        if selectedTransport == .nearField {
          Text("After confirming, hold your ID card against the top of your iPhone.")
        }
      }
    }

    private func handlePhaseChange(
      from previous: IOSWebEidCoordinator.Phase,
      to updated: IOSWebEidCoordinator.Phase
    ) {
      switch updated {
      case .prompting(let session) where !session.isBusy:
        enteredPin = ""
        if case .prompting(let prior) = previous, prior.request.nonce != session.request.nonce {
          enteredCan = ""
        }

      case .completed, .blockingNotice, .idle:
        clearSecrets()

      default:
        break
      }
    }

    private func syncTransportSelection() {
      let available = CardMaintenance.availableTransports
      if !available.contains(selectedTransport) {
        selectedTransport = CardMaintenance.preferredTransport
      }
    }

    private func submitAction(role: CredentialRole?, needsCan: Bool) {
      let submittedPin = role != nil ? enteredPin : nil
      let submittedCan = needsCan ? enteredCan : nil
      clearSecrets()
      coordinator.submit(
        pin: submittedPin,
        cardAccessNumber: submittedCan,
        transport: selectedTransport
      )
    }

    private func clearSecrets() {
      enteredPin = ""
      enteredCan = ""
    }
  }

#endif
