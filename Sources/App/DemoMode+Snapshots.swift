// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS) || os(macOS)

  import CardCore

  extension DemoMode {
    // MARK: Static Properties

    /// Default FINEID citizen bounds when no card profile is supplied.
    internal static let pinLengths = CardPinLengths.notListed(numbering: .citizen)

    // MARK: Static Functions

    internal static func pinLengths(for card: VirtualIDCard.CardState) -> CardPinLengths {
      card.profile.pinLengths
    }

    internal static func maintenanceSnapshot(
      from snapshot: VirtualIDCard.Snapshot,
      retryReport: VirtualIDCard.RetryReport?,
      report suppliedReport: CredentialProbeReport?
    ) -> CardMaintenance.Snapshot {
      let card = snapshot.card
      let report =
        suppliedReport
        ?? retryReport.map { Self.report(from: $0, card: card) }
        ?? Self.report(from: card)
      let activationNeeds =
        card.profile.supportsFactoryActivation
        ? CardActivationNeeds(
          pin1: card.pin1.isFactoryValue,
          pin2: card.pin2.isFactoryValue)
        : CardActivationNeeds(pin1: false, pin2: false)
      return CardMaintenance.Snapshot(
        report: report,
        activationNeeds: activationNeeds,
        activation: .citizen(card.activationScheme),
        pinLengths: Self.pinLengths(for: card))
    }

    internal static func report(
      from card: VirtualIDCard.CardState
    ) -> CredentialProbeReport {
      CredentialProbeReport(
        pin1: retryOutcome(card.pin1.attemptsRemaining),
        pin2: retryOutcome(card.pin2.attemptsRemaining),
        puk: retryOutcome(card.puk.attemptsRemaining),
        pristineAllowance: card.profile.pristineAllowance,
        pin2RequiresChangeBeforeSigning:
          card.profile.isEstonian && card.pin2RequiresChangeBeforeSigning,
        isEstonianCard: card.profile.isEstonian)
    }

    internal static func report(
      from report: VirtualIDCard.RetryReport,
      card: VirtualIDCard.CardState
    ) -> CredentialProbeReport {
      CredentialProbeReport(
        pin1: retryOutcome(report.pin1),
        pin2: retryOutcome(report.pin2),
        puk: retryOutcome(report.puk),
        pristineAllowance: card.profile.pristineAllowance,
        pin2RequiresChangeBeforeSigning:
          card.profile.isEstonian && card.pin2RequiresChangeBeforeSigning,
        isEstonianCard: card.profile.isEstonian)
    }

    internal static func retryOutcome(_ attempts: UInt8) -> RetryProbeOutcome {
      guard let count = RetryCount(attemptsRemaining: attempts) else {
        return .noInformation
      }
      return count.isBlocked ? .locked : .remaining(count)
    }

    internal static func outcome(
      from outcome: VirtualIDCard.CredentialOutcome
    ) -> CardMaintenance.Outcome {
      switch outcome {
      case .success:
        .success

      case .alreadyActivated:
        .alreadyActivated

      case .invalidEntry:
        .invalidEntry

      case .blocked:
        .pinBlocked

      case .rejected(let remaining):
        RetryCount(attemptsRemaining: remaining)
          .map { .rejected(remaining: $0) }
          ?? .failed

      case .refusedLowAttempts:
        .floorRefused(.refuseLowAttempts)

      case .transportFailure(let effect):
        switch effect {
        case .connectionLost, .readerDisconnected, .cardRemoved:
          .noCard

        case .timeout, .malformedResponse, .tokenNotPublished:
          .failed
        }
      }
    }
  }

#endif
