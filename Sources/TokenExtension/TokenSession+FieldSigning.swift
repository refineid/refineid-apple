// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

@_spi(TokenExtension) import CardCore
// swiftlint:disable:previous attributes
import CryptoTokenKit
import Foundation

extension TokenSession {
  private static let heldSessionWaitSeconds: TimeInterval = 3

  /// The contactless signature, in the order the ~2-second NFC field allows.
  ///
  /// Consumes any session-local `CollectedPrompt` immediately at entry so no
  /// early exit or non-prompt branch can leave a stale PIN behind for a later
  /// ceremony. Lease-bound prompts are staged directly in `Pin1Memory` keyed by
  /// `leaseID` at sheet completion so CTK session recreation preserves them.
  internal func signInField(
    token: Token,
    dataToSign: Data,
    algorithm: TKTokenKeyAlgorithm
  ) throws -> Data {
    let rawPrompt = takeCollectedPrompt()
    try validateContactlessCardMode(for: token)
    guard
      let request = SigningAlgorithmResolver.resolve(
        algorithm,
        input: dataToSign,
        profile: token.keyProfile
      )
    else {
      throw TKError(.badParameter)
    }
    let disposition = evaluateFieldDisposition(for: token.chipSerial, digest: request.digest)
    if disposition == .terminated {
      throw TKError(.canceledByUser)
    }
    let boundPrompt = rawPrompt.flatMap { candidate in
      WebEidTokenSignPolicy.acceptsPrompt(candidate.binding, for: disposition) ? candidate : nil
    }
    let authorizationStarted = ContinuousClock.now
    guard hasAuthorizedPinReady(token: token, disposition: disposition, prompt: boundPrompt) else {
      markFieldReuseRejected()
      TokenLog.trace(
        "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=none authorized=false"
      )
      throw TKError(.authenticationNeeded)
    }
    try requireActiveField(token: token, disposition: disposition, prompt: boundPrompt)
    try verifyLeaseStillActiveBeforeSpendingPin(
      disposition: disposition,
      digest: request.digest,
      serial: token.chipSerial
    )
    let authorized = try claimAuthorizedPin(
      token: token,
      disposition: disposition,
      prompt: boundPrompt
    )
    TokenLog.trace(
      "sign: authorization elapsedMs="
        + TraceTiming.milliseconds(authorizationStarted.duration(to: ContinuousClock.now))
        + " session=\(sessionID)"
    )
    return try finishFieldSign(
      token: token,
      authorized: authorized,
      disposition: disposition,
      request: request
    )
  }

  private func evaluateFieldDisposition(
    for serial: ChipSerial,
    digest: Data
  ) -> WebEidTokenSignPolicy.Disposition {
    Pin1Memory.shared.purgeExpiredLeasedCandidates()
    let leaseSnapshot = currentLeaseSnapshot(matchingDigest: digest)
    Pin1Memory.shared.removeLeasedCandidates(leaseIDs: leaseSnapshot.terminatedLeaseIDs)
    PendingSigningState.shared.clear(serial: serial, leaseIDs: leaseSnapshot.terminatedLeaseIDs)
    return WebEidTokenSignPolicy.evaluate(snapshot: leaseSnapshot)
  }

  private func finishFieldSign(
    token: Token,
    authorized: consuming AuthorizedPin1,
    disposition: WebEidTokenSignPolicy.Disposition,
    request: SignRequest
  ) throws -> Data {
    let verifiedFreshBoundPin =
      authorized.origin == .leasedCandidate || authorized.origin == .prompt
    let signature = try performedInField(
      token: token,
      authorized: authorized,
      disposition: disposition,
      request: request
    )
    if let receipt = WebEidTokenSignPolicy.makeReceiptIfEligible(
      disposition: disposition,
      verifiedFreshBoundPin: verifiedFreshBoundPin,
      signingDigest: request.digest,
      signature: signature,
      certificateSHA256: token.leafCertificateSHA256
    ) {
      guard writeFreshPinReceipt(receipt) else {
        TokenLog.error("sign: failed to persist Web eID fresh-PIN receipt")
        throw TKError(.communicationError)
      }
    }
    clearPendingSign(for: token.chipSerial, disposition: disposition)
    return signature
  }

  private func validateContactlessCardMode(for token: Token) throws {
    #if os(iOS)
      guard
        token.unsealing.contactlessKind
          == ContactlessCardKindStore.load()
          .gated(organizationSupported: OrganizationCardSupport.isEnabled)
      else {
        #if DEBUG
          DevErrorLog.report("NFC signature refused: card mode changed", source: .tokenExtension)
        #endif
        throw TKError(.tokenNotFound)
      }
    #endif
  }

  private func verifyLeaseStillActiveBeforeSpendingPin(
    disposition: WebEidTokenSignPolicy.Disposition,
    digest: Data,
    serial: ChipSerial
  ) throws {
    guard case .matched(let lease) = disposition else { return }
    guard isLeaseStillActive(lease, matchingDigest: digest) else {
      Pin1Memory.shared.removeLeasedCandidates(leaseIDs: [lease.leaseID])
      PendingSigningState.shared.clear(serial: serial, leaseID: lease.leaseID)
      TokenLog.notice("sign: Web eID lease revoked or expired before VERIFY - cancelling")
      throw TKError(.canceledByUser)
    }
  }

  private func requireActiveField(
    token: Token,
    disposition: WebEidTokenSignPolicy.Disposition,
    prompt: CollectedPrompt?
  ) throws {
    let slotState = token.smartCard.slot.state
    guard slotState == .validCard, token.heldSession.isAvailable else {
      promotePromptForPendingField(token: token, disposition: disposition, prompt: prompt)
      recordPendingSignForField(token: token, disposition: disposition)
      TokenLog.notice(
        "sign: contactless card absent (slotState=\(slotState.rawValue)) "
          + "- tokenNotFound session=\(sessionID)"
      )
      token.heldSession.release(reason: .signingFailed)
      throw TKError(.tokenNotFound)
    }
    guard token.heldSession.waitForAvailable(timeout: Self.heldSessionWaitSeconds) else {
      promotePromptForPendingField(token: token, disposition: disposition, prompt: prompt)
      recordPendingSignForField(token: token, disposition: disposition)
      TokenLog.notice(
        "sign: retained field unavailable before verify (released or expired) - tokenNotFound session=\(sessionID)"
      )
      throw TKError(.tokenNotFound)
    }
  }

  private func recordPendingSignForField(
    token: Token,
    disposition: WebEidTokenSignPolicy.Disposition
  ) {
    switch disposition {
    case .matched(let lease):
      PendingSigningState.shared.recordPendingSign(
        serial: token.chipSerial,
        leaseID: lease.leaseID
      )

    case .unleased:
      PendingSigningState.shared.recordPendingSign(serial: token.chipSerial, leaseID: nil)

    case .indeterminate, .terminated:
      break
    }
  }

  private func promotePromptForPendingField(
    token: Token,
    disposition: WebEidTokenSignPolicy.Disposition,
    prompt: CollectedPrompt?
  ) {
    guard let prompt, WebEidTokenSignPolicy.acceptsPrompt(prompt.binding, for: disposition) else {
      return
    }
    switch disposition {
    case .matched(let lease):
      let target = Pin1Memory.LeasedTarget(
        serial: token.chipSerial,
        operationID: prompt.operationID,
        leaseID: lease.leaseID,
        expiresAt: lease.expiresAt
      )
      let staged = Pin1Memory.shared.stageLeasedCandidate(digits: prompt.digits, for: target)
      TokenLog.notice("sign: promoted leased candidate staged=\(staged) session=\(sessionID)")

    case .unleased:
      let staged = Pin1Memory.shared.stageCandidate(
        digits: prompt.digits,
        serial: token.chipSerial,
        operationID: prompt.operationID
      )
      TokenLog.notice("sign: promoted unleased candidate staged=\(staged) session=\(sessionID)")

    case .indeterminate, .terminated:
      break
    }
  }

  private func hasAuthorizedPinReady(
    token: Token,
    disposition: WebEidTokenSignPolicy.Disposition,
    prompt: CollectedPrompt?
  ) -> Bool {
    switch disposition {
    case .matched(let lease):
      return Pin1Memory.shared.holdsLeasedCandidate(
        serial: token.chipSerial,
        leaseID: lease.leaseID
      ) || prompt != nil

    case .indeterminate:
      return prompt != nil

    case .unleased:
      let hasAccepted =
        token.contactlessEpoch.map { epoch in
          Pin1Memory.shared.holdsAccepted(serial: token.chipSerial, forContactlessEpoch: epoch)
        } ?? Pin1Memory.shared.holdsAccepted(serial: token.chipSerial)
      return hasAccepted
        || Pin1Memory.shared.holdsUnleasedCandidate(serial: token.chipSerial)
        || prompt != nil

    case .terminated:
      return false
    }
  }

  private func claimAuthorizedPin(
    token: Token,
    disposition: WebEidTokenSignPolicy.Disposition,
    prompt: CollectedPrompt?
  ) throws -> AuthorizedPin1 {
    switch disposition {
    case .matched(let lease):
      if let leasedCandidate = Pin1Memory.shared.takeLeasedCandidate(
        serial: token.chipSerial,
        leaseID: lease.leaseID
      ) {
        TokenLog.trace(
          "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=leasedCandidate authorized=true"
        )
        return AuthorizedPin1(pin1: leasedCandidate, origin: .leasedCandidate)
      }
      return try claimPromptPin(prompt, token: token)

    case .indeterminate:
      return try claimPromptPin(prompt, token: token)

    case .unleased:
      let accepted: Pin1?
      if let epoch = token.contactlessEpoch {
        accepted = Pin1Memory.shared.checkoutAccepted(
          serial: token.chipSerial,
          forContactlessEpoch: epoch
        )
      } else {
        accepted = Pin1Memory.shared.checkoutAccepted(serial: token.chipSerial)
      }
      if let accepted {
        TokenLog.trace(
          "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=accepted authorized=true"
        )
        return AuthorizedPin1(pin1: accepted, origin: .acceptedMemory)
      }
      if let candidate = Pin1Memory.shared.checkoutCandidate(serial: token.chipSerial) {
        TokenLog.trace(
          "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=candidate authorized=true"
        )
        return AuthorizedPin1(pin1: candidate, origin: .candidate)
      }
      return try claimPromptPin(prompt, token: token)

    case .terminated:
      throw TKError(.canceledByUser)
    }
  }

  private func claimPromptPin(
    _ prompt: CollectedPrompt?,
    token: Token
  ) throws -> AuthorizedPin1 {
    if let prompt, let pin = Pin1(digits: prompt.digits) {
      TokenLog.trace(
        "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=prompt authorized=true"
      )
      return AuthorizedPin1(pin1: pin, origin: .prompt)
    }
    markFieldReuseRejected()
    throw TKError(.authenticationNeeded)
  }

  private func performedInField(
    token: Token,
    authorized: consuming AuthorizedPin1,
    disposition: WebEidTokenSignPolicy.Disposition,
    request: SignRequest
  ) throws -> Data {
    let origin = authorized.origin
    let pin1 = authorized.pin1
    let guardCheck = makeLeaseGuard(
      disposition: disposition,
      digest: request.digest,
      serial: token.chipSerial
    )
    let policy = FieldSignature.Policy(
      allowCachedPin1: disposition.allowsCachedPin1,
      beforePinCommand: guardCheck,
      beforeSignCommand: guardCheck
    )
    do {
      switch token.unsealing {
      case .cardAccessNumber(let accessNumber):
        return try FieldSignature(token: token, accessNumber: accessNumber)
          .perform(pin1: pin1, origin: origin, policy: policy, request: request)

      case .organizationPin:
        return try OrganizationFieldSignature(token: token)
          .perform(pin1: pin1, origin: origin, policy: policy, request: request)

      case .plain:
        throw TKError(.authenticationNeeded)
      }
    } catch {
      throw mapFieldFailure(error, token: token, disposition: disposition)
    }
  }

  private func mapFieldFailure(
    _ error: any Error,
    token: Token,
    disposition: WebEidTokenSignPolicy.Disposition
  ) -> any Error {
    token.heldSession.release(reason: .signingFailed)
    switch error {
    case SmartCardChannel.TransportError.responseTimedOut:
      recordPendingSignForField(token: token, disposition: disposition)
      TokenLog.notice(
        "sign: transport timed out - requesting scan via tokenNotFound session=\(sessionID)"
      )
      return TKError(.tokenNotFound)

    case SecureMessagingChannel.Failure.macMismatch,
      SecureMessagingChannel.Failure.malformedResponse:
      TokenLog.error("sign: secure channel integrity failure (\(error)) - failing closed")
      return TKError(.corruptedData)

    case let channelError as SecureMessagingChannel.Failure:
      TokenLog.error("sign: secure channel protocol failure (\(channelError)) - failing closed")
      return TKError(.communicationError)

    case CardOperationError.sessionUnavailable:
      recordPendingSignForField(token: token, disposition: disposition)
      TokenLog.notice(
        "sign: retained field unavailable - requesting fresh token session=\(sessionID)"
      )
      return TKError(.tokenNotFound)

    case let cardError as CardOperationError:
      _ = cardError
      return TKError(.communicationError)

    case let tokenError as TokenError:
      return tokenError.asTKError

    case let tkError as TKError:
      return tkError

    default:
      recordPendingSignForField(token: token, disposition: disposition)
      TokenLog.error(
        "sign: transport failure (\(error)) - requesting scan via tokenNotFound session=\(sessionID)"
      )
      return TKError(.tokenNotFound)
    }
  }
}
