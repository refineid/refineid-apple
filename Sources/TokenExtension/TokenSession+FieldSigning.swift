// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

@_spi(TokenExtension) import CardCore
// swiftlint:disable:previous attributes
import CryptoTokenKit
import Foundation

extension TokenSession {
  private static let heldSessionWaitSeconds: TimeInterval = 3

  /// The contactless signature, in the order the field allows.
  internal func signInField(
    token: Token,
    dataToSign: Data,
    algorithm: TKTokenKeyAlgorithm
  ) throws -> Data {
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
    let leaseSnapshot = currentLeaseSnapshot(matchingDigest: request.digest)
    Pin1Memory.shared.purgeLeasedCandidates(keeping: leaseSnapshot.activeLeaseIDs)
    let matchedLease = leaseSnapshot.matchedLease
    let allowCachedPin1 = !leaseSnapshot.hasUnreadableOrActiveLease
    let authorizationStarted = ContinuousClock.now
    guard hasAuthorizedPinReady(token: token, leaseSnapshot: leaseSnapshot) else {
      TokenLog.trace(
        "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=none authorized=false"
      )
      throw TKError(.authenticationNeeded)
    }
    try requireActiveField(token: token, matchedLease: matchedLease)
    try verifyLeaseStillActiveBeforeSpendingPin(
      matchedLease: matchedLease,
      digest: request.digest,
      serial: token.chipSerial
    )
    let authorized = try claimAuthorizedPin(
      token: token,
      matchedLease: matchedLease,
      allowCachedPin1: allowCachedPin1
    )
    TokenLog.trace(
      "sign: authorization elapsedMs="
        + TraceTiming.milliseconds(authorizationStarted.duration(to: ContinuousClock.now))
        + " session=\(sessionID)"
    )
    return try finishFieldSign(
      token: token,
      authorized: authorized,
      allowCachedPin1: allowCachedPin1,
      matchedLease: matchedLease,
      request: request
    )
  }

  private func finishFieldSign(
    token: Token,
    authorized: consuming AuthorizedPin1,
    allowCachedPin1: Bool,
    matchedLease: WebEidFreshPinLease?,
    request: SignRequest
  ) throws -> Data {
    let signature = try performedInField(
      token: token,
      authorized: authorized,
      allowCachedPin1: allowCachedPin1,
      matchedLeaseID: matchedLease?.leaseID,
      request: request
    )
    try persistFreshPinReceiptIfLeased(
      matchedLease: matchedLease,
      digest: request.digest,
      signature: signature,
      token: token
    )
    PendingSigningState.shared.clear(serial: token.chipSerial, leaseID: matchedLease?.leaseID)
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
    matchedLease: WebEidFreshPinLease?,
    digest: Data,
    serial: ChipSerial
  ) throws {
    guard let lease = matchedLease else { return }
    guard isLeaseStillActive(lease, matchingDigest: digest) else {
      _ = Pin1Memory.shared.takeLeasedCandidate(serial: serial, leaseID: lease.leaseID)
      _ = takeCollectedPrompt()
      PendingSigningState.shared.clear(serial: serial, leaseID: lease.leaseID)
      TokenLog.notice("sign: Web eID lease revoked or expired before VERIFY - cancelling")
      throw TKError(.canceledByUser)
    }
  }

  private func persistFreshPinReceiptIfLeased(
    matchedLease: WebEidFreshPinLease?,
    digest: Data,
    signature: Data,
    token: Token
  ) throws {
    guard let lease = matchedLease else { return }
    let receipt = WebEidFreshPinReceipt(
      leaseID: lease.leaseID,
      signingDigest: digest,
      signature: signature,
      certificateSHA256: token.leafCertificateSHA256
    )
    guard writeFreshPinReceipt(receipt) else {
      TokenLog.error("sign: failed to persist Web eID fresh-PIN receipt")
      throw TKError(.communicationError)
    }
  }

  private func requireActiveField(
    token: Token,
    matchedLease: WebEidFreshPinLease?
  ) throws {
    let slotState = token.smartCard.slot.state
    guard slotState == .validCard, token.heldSession.isAvailable else {
      promoteCollectedPinForPendingField(token: token, matchedLease: matchedLease)
      PendingSigningState.shared.recordPendingSign(
        serial: token.chipSerial,
        leaseID: matchedLease?.leaseID
      )
      TokenLog.notice(
        "sign: contactless card absent (slotState=\(slotState.rawValue)) "
          + "- tokenNotFound session=\(sessionID)"
      )
      token.heldSession.release(reason: .signingFailed)
      throw TKError(.tokenNotFound)
    }
    guard token.heldSession.waitForAvailable(timeout: Self.heldSessionWaitSeconds) else {
      promoteCollectedPinForPendingField(token: token, matchedLease: matchedLease)
      PendingSigningState.shared.recordPendingSign(
        serial: token.chipSerial,
        leaseID: matchedLease?.leaseID
      )
      TokenLog.notice(
        "sign: retained field unavailable before verify (released or expired) - tokenNotFound session=\(sessionID)"
      )
      throw TKError(.tokenNotFound)
    }
  }

  private func promoteCollectedPinForPendingField(
    token: Token,
    matchedLease: WebEidFreshPinLease?
  ) {
    guard let prompt = takeCollectedPrompt() else { return }
    let staged: Bool
    if let lease = matchedLease {
      staged = Pin1Memory.shared.stageLeasedCandidate(
        digits: prompt.digits,
        serial: token.chipSerial,
        operationID: prompt.operationID,
        leaseID: lease.leaseID
      )
    } else {
      staged = Pin1Memory.shared.stageCandidate(
        digits: prompt.digits,
        serial: token.chipSerial,
        operationID: prompt.operationID
      )
    }
    TokenLog.notice(
      "sign: promoted field candidate staged=\(staged) leased=\(matchedLease != nil) "
        + "session=\(sessionID)"
    )
  }

  private func hasAuthorizedPinReady(
    token: Token,
    leaseSnapshot: WebEidFreshPinLeaseStore.ActiveLeaseSnapshot
  ) -> Bool {
    if let lease = leaseSnapshot.matchedLease {
      return Pin1Memory.shared.holdsLeasedCandidate(
        serial: token.chipSerial,
        leaseID: lease.leaseID
      ) || hasCollectedPrompt()
    }
    if !leaseSnapshot.hasUnreadableOrActiveLease,
      Pin1Memory.shared.holdsAccepted(serial: token.chipSerial)
    {
      return true
    }
    return Pin1Memory.shared.holdsUnleasedCandidate(serial: token.chipSerial)
      || hasCollectedPrompt()
  }

  private func claimAuthorizedPin(
    token: Token,
    matchedLease: WebEidFreshPinLease?,
    allowCachedPin1: Bool
  ) throws -> AuthorizedPin1 {
    if let lease = matchedLease {
      if let leasedCandidate = Pin1Memory.shared.takeLeasedCandidate(
        serial: token.chipSerial,
        leaseID: lease.leaseID
      ) {
        TokenLog.trace(
          "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=leasedCandidate authorized=true"
        )
        return AuthorizedPin1(pin1: leasedCandidate, origin: .candidate)
      }
      return try claimCollectedPromptPin(token: token)
    }
    if allowCachedPin1,
      let accepted = Pin1Memory.shared.checkoutAccepted(serial: token.chipSerial)
    {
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
    return try claimCollectedPromptPin(token: token)
  }

  private func claimCollectedPromptPin(token: Token) throws -> AuthorizedPin1 {
    if let prompt = takeCollectedPrompt(), let pin = Pin1(digits: prompt.digits) {
      TokenLog.trace(
        "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=prompt authorized=true"
      )
      return AuthorizedPin1(pin1: pin, origin: .prompt)
    }
    throw TKError(.authenticationNeeded)
  }

  private func performedInField(
    token: Token,
    authorized: consuming AuthorizedPin1,
    allowCachedPin1: Bool,
    matchedLeaseID: UUID?,
    request: SignRequest
  ) throws -> Data {
    let origin = authorized.origin
    let pin1 = authorized.pin1
    do {
      switch token.unsealing {
      case .cardAccessNumber(let accessNumber):
        return try FieldSignature(token: token, accessNumber: accessNumber)
          .perform(
            pin1: pin1,
            origin: origin,
            allowCachedPin1: allowCachedPin1,
            request: request
          )

      case .organizationPin:
        return try OrganizationFieldSignature(token: token)
          .perform(
            pin1: pin1,
            origin: origin,
            allowCachedPin1: allowCachedPin1,
            request: request
          )

      case .plain:
        throw TKError(.authenticationNeeded)
      }
    } catch {
      throw mapFieldFailure(error, token: token, matchedLeaseID: matchedLeaseID)
    }
  }

  private func mapFieldFailure(
    _ error: any Error,
    token: Token,
    matchedLeaseID: UUID?
  ) -> any Error {
    token.heldSession.release(reason: .signingFailed)
    switch error {
    case SmartCardChannel.TransportError.responseTimedOut:
      PendingSigningState.shared.recordPendingSign(
        serial: token.chipSerial,
        leaseID: matchedLeaseID
      )
      TokenLog.notice(
        "sign: transport timed out - requesting scan via tokenNotFound session=\(sessionID)"
      )
      return TKError(.tokenNotFound)

    case let channelError as SecureMessagingChannel.Failure:
      PendingSigningState.shared.recordPendingSign(
        serial: token.chipSerial,
        leaseID: matchedLeaseID
      )
      TokenLog.error(
        "sign: secure channel failed (\(channelError)) - requesting scan session=\(sessionID)"
      )
      return TKError(.tokenNotFound)

    case CardOperationError.sessionUnavailable:
      PendingSigningState.shared.recordPendingSign(
        serial: token.chipSerial,
        leaseID: matchedLeaseID
      )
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
      PendingSigningState.shared.recordPendingSign(
        serial: token.chipSerial,
        leaseID: matchedLeaseID
      )
      TokenLog.error(
        "sign: transport failure (\(error)) - requesting scan via tokenNotFound session=\(sessionID)"
      )
      return TKError(.tokenNotFound)
    }
  }
}
