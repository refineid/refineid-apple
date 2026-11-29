// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import SwiftUI

  /// Interactive iOS sheet for completing a Web eID authentication, certificate
  /// lookup, or qualified signature requested by Mobile Safari over NFC or an
  /// attached smart-card reader.
  internal struct IOSWebEidSheetView: View {
    // MARK: Nested Types

    private enum Layout {
      static let statusIconSize: CGFloat = 48
      static let statusSpacing: CGFloat = 14
      static let statusPadding: CGFloat = 24
    }

    private struct StatusPresentation {
      let symbol: String
      let tint: Color
      let heading: String
      let origin: String
      let detail: String
      let buttonTitle: String
    }

    // MARK: Properties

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
      .onAppear {
        selectedTransport = CardMaintenance.preferredTransport
      }
      .onDisappear {
        clearSecrets()
      }
      .onChange(of: coordinator.phase) { _, updated in
        switch updated {
        case .prompting(let session) where !session.isBusy:
          enteredPin = ""

        case .completed, .blockingNotice:
          clearSecrets()

        default:
          break
        }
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
        statusScreen(
          StatusPresentation(
            symbol: "exclamationmark.triangle.fill",
            tint: .orange,
            heading: title,
            origin: origin,
            detail: message,
            buttonTitle: String(localized: "OK")
          )
        )
        .navigationTitle(title)

      case .completed(let origin, let title):
        statusScreen(
          StatusPresentation(
            symbol: "checkmark.circle.fill",
            tint: .green,
            heading: title,
            origin: origin,
            detail: String(localized: "Return to Safari to continue."),
            buttonTitle: String(localized: "Done")
          )
        )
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
        requestHeaderSection(session)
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

    private func requestHeaderSection(_ session: IOSWebEidCoordinator.ActiveSession) -> some View {
      Section {
        LabeledContent(
          String(localized: "Website"),
          value: WebEidLabels.originText(for: session.request.command)
        )
        if let holderName = session.holderName, !holderName.isEmpty {
          LabeledContent(String(localized: "Card"), value: holderName)
        }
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
        TextField(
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

    private func statusScreen(_ presentation: StatusPresentation) -> some View {
      VStack(spacing: Layout.statusSpacing) {
        Spacer()
        Image(systemName: presentation.symbol)
          .font(.system(size: Layout.statusIconSize))
          .foregroundStyle(presentation.tint)
          .accessibilityHidden(true)
        Text(presentation.heading)
          .font(.title3.weight(.semibold))
          .multilineTextAlignment(.center)
        Text(presentation.origin)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        Text(presentation.detail)
          .font(.body)
          .multilineTextAlignment(.center)
        Button(presentation.buttonTitle) {
          clearSecrets()
          coordinator.handleSheetDismissed()
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("webEidDone")
        Spacer()
      }
      .padding(Layout.statusPadding)
    }

    private func submitAction(role: CredentialRole?, needsCan: Bool) {
      let submittedPin = role != nil ? enteredPin : nil
      let submittedCan = needsCan ? enteredCan : nil
      enteredPin = ""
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
