// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation

  /// Card execution and failure handling for ``IOSWebEidCoordinator``.
  extension IOSWebEidCoordinator {
    internal final class CancellationLatch: @unchecked Sendable {
      private let lock = NSLock()
      private var cancelled = false

      internal var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
      }

      internal func trip() {
        lock.lock()
        cancelled = true
        lock.unlock()
      }
    }

    /// Runs the active Web eID command against the card over `transport`.
    internal func submit(
      pin: String?,
      cardAccessNumber: String?,
      transport: CardMaintenance.Transport
    ) {
      checkExternalCancellation()
      guard case .prompting(var session) = phase, !session.isBusy, executionTask == nil else {
        return
      }
      guard Date() < session.request.expiresAt else {
        finishWithError(WebEidLabels.timeoutError, session: session, showNotice: nil)
        return
      }
      session.isBusy = true
      session.retryMessage = nil
      phase = .prompting(session)
      let request = session.request
      let canToOffer = transport == .nearField ? cardAccessNumber : nil
      let runExecutor = executor
      let bridgeStore = store
      let latch = CancellationLatch()
      activeLatch = latch
      let shouldContinue: @Sendable () -> Bool = {
        !latch.isCancelled
          && Date() < request.expiresAt
          && !bridgeStore.isCancelled(nonce: request.nonce)
      }
      executionTask = Task { [weak self] in
        let result = await runExecutor(
          request.command,
          pin,
          transport,
          canToOffer,
          shouldContinue
        )
        let completedAt = Date()
        guard let self else { return }
        executionTask = nil
        if activeLatch === latch {
          activeLatch = nil
        }
        if latch.isCancelled || store.isCancelled(nonce: request.nonce) {
          store.removeCancellation(nonce: request.nonce)
          return
        }
        guard !Task.isCancelled else { return }
        handleExecutionResult(
          result,
          nonce: request.nonce,
          transport: transport,
          completedAt: completedAt
        )
      }
    }

    internal func finishWithError(
      _ error: WebEidError,
      session: ActiveSession,
      showNotice: String?
    ) {
      activeLatch?.trip()
      expiryTask?.cancel()
      expiryTask = nil
      // Leave executionTask non-nil until the task drains so a successor cannot race it.
      executionTask?.cancel()
      _ = deliver(
        WebEidBridgeResponse(nonce: session.request.nonce, error: error),
        expiresAt: session.request.expiresAt
      )
      if let showNotice {
        phase = .blockingNotice(
          origin: WebEidLabels.originText(for: session.request.command),
          title: WebEidLabels.dialogTitle(for: session.request.command),
          message: showNotice
        )
      } else {
        phase = .idle
      }
    }

    private func handleExecutionResult(
      _ result: Result<WebEidResponsePayload, WebEidCardFailure>,
      nonce: UUID,
      transport: CardMaintenance.Transport,
      completedAt: Date
    ) {
      guard case .prompting(var session) = phase, session.request.nonce == nonce else { return }
      if store.isCancelled(nonce: nonce) {
        store.removeCancellation(nonce: nonce)
        expiryTask?.cancel()
        expiryTask = nil
        phase = .idle
        return
      }
      guard completedAt < session.request.expiresAt else {
        finishWithError(WebEidLabels.timeoutError, session: session, showNotice: nil)
        return
      }
      switch result {
      case .success(let payload):
        expiryTask?.cancel()
        expiryTask = nil
        let delivered = deliver(
          WebEidBridgeResponse(nonce: nonce, payload: payload),
          expiresAt: session.request.expiresAt
        )
        if delivered {
          phase = .completed(
            origin: WebEidLabels.originText(for: session.request.command),
            title: WebEidLabels.dialogTitle(for: session.request.command)
          )
        } else {
          phase = .blockingNotice(
            origin: WebEidLabels.originText(for: session.request.command),
            title: WebEidLabels.dialogTitle(for: session.request.command),
            message: String(localized: "Could not deliver the response to Safari.")
          )
        }

      case .failure(let failure):
        session.isBusy = false
        handleFailure(failure, session: session, transport: transport)
      }
    }

    private func handleFailure(
      _ failure: WebEidCardFailure,
      session: ActiveSession,
      transport: CardMaintenance.Transport
    ) {
      let role = WebEidLabels.requiredRole(for: session.request.command) ?? .pin1
      switch failure {
      case .pinRejected(let remaining):
        handlePinRejected(role: role, remaining: remaining, session: session)

      case .pinBlocked:
        let message = CredentialOutcomeMessage.blocked(role, numbering: session.numbering)
        finishWithError(WebEidLabels.cancelledError, session: session, showNotice: message)

      case .retryFloorRefused(let verdict, let remaining):
        let message = CredentialOutcomeMessage.floorRefusal(
          role: role,
          verdict: verdict,
          remaining: remaining,
          numbering: session.numbering
        )
        finishWithError(WebEidLabels.cancelledError, session: session, showNotice: message)

      case .pin2RequiresChangeBeforeSigning:
        finishWithError(
          WebEidLabels.cancelledError,
          session: session,
          showNotice: String(localized: "Change PIN 2 so you can sign documents.")
        )

      case .invalidated:
        finishWithError(
          WebEidLabels.cancelledError,
          session: session,
          showNotice: String(localized: "The credential on the card is invalidated.")
        )

      case .certificateMismatch, .invalidPinEntry, .noCard:
        handleRetryableFailure(failure, session: session, transport: transport)

      case .certificateUnavailable:
        finishWithError(
          WebEidError(code: .nativeFatal, message: "No suitable certificate was found on the card"),
          session: session,
          showNotice: String(localized: "No suitable certificate was found on the card.")
        )

      case .unsupportedAlgorithm, .cardError:
        finishWithError(
          WebEidError(code: .nativeFatal, message: "Card operation failed"),
          session: session,
          showNotice: String(localized: "Could not complete the card operation.")
        )
      }
    }

    private func handlePinRejected(
      role: CredentialRole,
      remaining: RetryCount,
      session: ActiveSession
    ) {
      let presented: PresentedCredential = role == .pin2 ? .pin2 : .pin1
      if RetryFloor.evaluate(freshReading: remaining) == .proceed {
        var updated = session
        updated.retryMessage = CredentialOutcomeMessage.rejection(
          presented,
          remaining: remaining,
          numbering: session.numbering
        )
        phase = .prompting(updated)
        return
      }
      let message = CredentialOutcomeMessage.floorRefusal(
        role: role,
        verdict: .refuseLowAttempts,
        remaining: remaining,
        numbering: session.numbering
      )
      finishWithError(WebEidLabels.cancelledError, session: session, showNotice: message)
    }

    private func handleRetryableFailure(
      _ failure: WebEidCardFailure,
      session: ActiveSession,
      transport: CardMaintenance.Transport
    ) {
      var updated = session
      switch failure {
      case .certificateMismatch:
        updated.retryMessage = String(
          localized: "Hold the card selected for signing against your device."
        )

      case .invalidPinEntry:
        updated.retryMessage = String(localized: "Check the PIN length and try again.")

      case .noCard where transport == .nearField:
        updated.requiresCardAccessNumberEntry = true
        updated.retryMessage = String(
          localized:
            "Could not read the card over NFC. Check the 6-digit card access number and try again."
        )

      default:
        updated.retryMessage = String(localized: "Insert your ID card into the reader.")
      }
      phase = .prompting(updated)
    }
  }

#endif
