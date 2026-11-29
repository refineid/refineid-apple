// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation

  /// Single-session iOS card execution for Web eID over NFC or an attached
  /// smart-card reader.
  extension WebEidCardRunner {
    /// Runs one Web eID command inside a single exclusive NFC or reader
    /// session.
    ///
    /// Personal cards (FINEID citizen, EstEID 2018, EstEID 2025) open with CAN
    /// PACE only, so certificate matching, EstEID 2025 initial PIN 2 checks,
    /// retry-floor probes, and the request deadline all run strictly before any
    /// PIN APDU is transmitted. Organization cards on NFC open PACE with the
    /// credential itself (`OrganizationCardStore.kind() == .organization`),
    /// where `PaceEstablishment` enforces the retry floor before spending a try.
    internal static func executeOnCard(
      command: WebEidCommand,
      pin: String?,
      transport: CardMaintenance.Transport,
      cardAccessNumber: String?,
      shouldContinue: @escaping @Sendable () -> Bool
    ) async -> Result<WebEidResponsePayload, WebEidCardFailure> {
      guard !Task.isCancelled, shouldContinue() else {
        return .failure(.cardError)
      }
      OrganizationCardStore.synchronize()
      let usesPinPace =
        OrganizationCardSupport.isEnabled && OrganizationCardStore.kind() == .organization
      let opener: CardMaintenance.CardOpener<Result<WebEidResponsePayload, WebEidCardFailure>>
      let operation: NearFieldOperation
      switch command {
      case .authenticate:
        guard let pin, Pin1(digits: pin) != nil else {
          return .failure(.invalidPinEntry)
        }
        opener =
          usesPinPace
          ? .pin(.pin1(pin), cardAccessNumber: cardAccessNumber) { outcome, _ in
            .failure(Self.mapOutcomeFailure(outcome))
          }
          : .cardAccessNumber(cardAccessNumber)
        operation = .authentication

      case .getSigningCertificate:
        opener = .cardAccessNumber(cardAccessNumber)
        operation = .identity

      case .sign:
        guard let pin, Pin2(digits: pin) != nil else {
          return .failure(.invalidPinEntry)
        }
        opener =
          usesPinPace
          ? .pin(.pin2(pin), cardAccessNumber: cardAccessNumber) { outcome, _ in
            .failure(Self.mapOutcomeFailure(outcome))
          }
          : .cardAccessNumber(cardAccessNumber)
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
        Self.runInSession(operations, command: command, pin: pin, shouldContinue: shouldContinue)
      }
      return answer ?? .failure(.noCard)
    }

    private static func runInSession(
      _ operations: CardOperations,
      command: WebEidCommand,
      pin: String?,
      shouldContinue: @escaping @Sendable () -> Bool
    ) -> Result<WebEidResponsePayload, WebEidCardFailure> {
      guard shouldContinue() else {
        return .failure(.cardError)
      }
      let policy = SessionPolicy(
        expectedIdentity: nil,
        expectedChipSerial: nil,
        shouldContinue: shouldContinue
      )
      switch command {
      case .authenticate(let origin, let challengeNonce, _):
        return authenticateInSession(
          operations,
          origin: origin,
          challengeNonce: challengeNonce,
          pinDigits: pin ?? "",
          policy: policy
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
          policy: policy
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
        return .pinRejected(remaining: remaining)

      case .pinBlocked:
        return .pinBlocked

      case .floorRefused(let verdict):
        return .retryFloorRefused(verdict: verdict, remaining: nil)

      case .invalidated:
        return .invalidated

      case .invalidEntry:
        return .invalidPinEntry

      case .pin2ChangeRequired:
        return .pin2RequiresChangeBeforeSigning

      case .noCard:
        return .noCard

      case .success:
        assertionFailure("Unexpected .success outcome inside opener refusal callback")
        return .cardError

      case .failed, .alreadyActivated:
        return .cardError
      }
    }
  }

#endif
