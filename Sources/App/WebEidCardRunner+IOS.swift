// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation

  /// Single-session iOS card execution for Web eID over NFC or an attached
  /// smart-card reader.
  extension WebEidCardRunner {
    /// Runs one Web eID command inside a single exclusive NFC or reader
    /// session, verifying retry floor, card identity, and EstEID 2025 initial
    /// PIN 2 requirements before spending a credential attempt.
    internal static func executeOnCard(
      command: WebEidCommand,
      pin: String?,
      transport: CardMaintenance.Transport,
      cardAccessNumber: String?
    ) async -> Result<WebEidResponsePayload, WebEidCardFailure> {
      guard !Task.isCancelled else {
        return .failure(.cardError)
      }
      let opener: CardMaintenance.CardOpener<Result<WebEidResponsePayload, WebEidCardFailure>>
      let operation: NearFieldOperation
      switch command {
      case .authenticate:
        guard let pin, Pin1(digits: pin) != nil else {
          return .failure(.invalidPinEntry)
        }
        opener = .pin(.pin1(pin), cardAccessNumber: cardAccessNumber) { outcome, _ in
          .failure(Self.mapOutcomeFailure(outcome))
        }
        operation = .authentication

      case .getSigningCertificate:
        opener = .cardAccessNumber(cardAccessNumber)
        operation = .identity

      case .sign:
        guard let pin, Pin2(digits: pin) != nil else {
          return .failure(.invalidPinEntry)
        }
        opener = .pin(.pin2(pin), cardAccessNumber: cardAccessNumber) { outcome, _ in
          .failure(Self.mapOutcomeFailure(outcome))
        }
        operation = .signature

      case .status:
        return .failure(.cardError)
      }

      let failedStep = Self.failedStepResolver(for: operation)
      let answer = await CardMaintenance.onCard(
        transport: transport,
        opener: opener,
        operation: operation,
        failedStep: failedStep
      ) { operations in
        Self.runInSession(operations, command: command, pin: pin)
      }
      return answer ?? .failure(.noCard)
    }

    private static func runInSession(
      _ operations: CardOperations,
      command: WebEidCommand,
      pin: String?
    ) -> Result<WebEidResponsePayload, WebEidCardFailure> {
      switch command {
      case .authenticate(let origin, let challengeNonce, _):
        return authenticateInSession(
          operations,
          origin: origin,
          challengeNonce: challengeNonce,
          pinDigits: pin ?? "",
          expectedIdentity: nil
        )

      case .getSigningCertificate:
        return getSigningCertificateInSession(
          operations,
          expectedIdentity: nil
        )

      case .sign(let request):
        return signInSession(
          operations,
          request: request,
          pinDigits: pin ?? "",
          expectedChipSerial: nil
        )

      case .status:
        return .failure(.cardError)
      }
    }

    private static func failedStepResolver(
      for operation: NearFieldOperation
    ) -> @Sendable (Result<WebEidResponsePayload, WebEidCardFailure>) -> NearFieldStep? {
      { result in
        Self.failedStep(of: result, operation: operation)
      }
    }

    private static func failedStep(
      of result: Result<WebEidResponsePayload, WebEidCardFailure>,
      operation: NearFieldOperation
    ) -> NearFieldStep? {
      switch result {
      case .success:
        return nil

      case .failure(let failure):
        switch failure {
        case .certificateMismatch, .certificateUnavailable:
          return .certificate

        case .pinRejected, .pinBlocked, .retryFloorRefused,
          .invalidPinEntry, .invalidated, .pin2RequiresChangeBeforeSigning:
          return .credential

        case .unsupportedAlgorithm, .cardError, .noCard:
          return operation == .identity ? .certificate : .signature
        }
      }
    }

    private static func mapOutcomeFailure(_ outcome: CardMaintenance.Outcome) -> WebEidCardFailure {
      switch outcome {
      case .rejected(let remaining):
        .pinRejected(remaining: remaining)

      case .pinBlocked:
        .pinBlocked

      case .floorRefused(let verdict):
        .retryFloorRefused(verdict: verdict, remaining: nil)

      case .invalidated:
        .invalidated

      case .invalidEntry:
        .invalidPinEntry

      case .pin2ChangeRequired:
        .pin2RequiresChangeBeforeSigning

      case .noCard:
        .noCard

      case .failed, .alreadyActivated, .success:
        .cardError
      }
    }
  }

#endif
