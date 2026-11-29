// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

@_spi(TokenExtension) import CardCore
// swiftlint:disable:previous attributes
import CryptoTokenKit
import Foundation

extension TokenSession {
  private static let heldSessionWaitSeconds: TimeInterval = 3

  /// The contactless signature, in the order the field allows.
  ///
  /// That order is the whole of it, and no other order works. Nothing on
  /// this path writes: the lines it takes are recorded in memory and
  /// written out by the exit line in ``tokenSession(_:sign:keyObjectID:algorithm:)``,
  /// because a keychain round trip inside the field is exactly the kind
  /// of cost that was measured losing the handshake.
  internal func signInField(
    token: Token,
    dataToSign: Data,
    algorithm: TKTokenKeyAlgorithm
  ) throws -> Data {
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
    guard
      let request = SigningAlgorithmResolver.resolve(
        algorithm,
        input: dataToSign,
        profile: token.keyProfile
      )
    else {
      throw TKError(.badParameter)
    }

    #if os(iOS)
      let matchedLeaseID = WebEidFreshPinLeaseStore.shared
        .activeLease(matchingDigest: request.digest)?.leaseID
    #else
      let matchedLeaseID: UUID? = nil
    #endif
    Pin1Memory.shared.purgeCandidates(notMatchingLeaseID: matchedLeaseID)

    // The first on-demand token publishes its identity without opening PACE.
    // Verify a matching PIN is ready BEFORE requesting a fresh NFC field so
    // CryptoTokenKit shows its origin-bearing PIN sheet first.
    let authorizationStarted = ContinuousClock.now
    guard hasAuthorizedPinReady(token: token, matchedLeaseID: matchedLeaseID) else {
      TokenLog.trace(
        "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=none authorized=false"
      )
      throw TKError(.authenticationNeeded)
    }
    try requireActiveField(token: token, matchedLeaseID: matchedLeaseID)

    let authorized = try claimAuthorizedPin(token: token, matchedLeaseID: matchedLeaseID)
    TokenLog.trace(
      "sign: authorization elapsedMs="
        + TraceTiming.milliseconds(authorizationStarted.duration(to: ContinuousClock.now))
        + " session=\(sessionID)"
    )
    return try performedInField(
      token: token,
      pin1: authorized.pin1,
      origin: authorized.origin,
      matchedLeaseID: matchedLeaseID,
      request: request
    )
  }

  private func requireActiveField(token: Token, matchedLeaseID: UUID?) throws {
    let slotState = token.smartCard.slot.state
    guard slotState == .validCard, token.heldSession.isAvailable else {
      promoteCollectedPinForPendingField(token: token, matchedLeaseID: matchedLeaseID)
      PendingSigningState.shared.recordPendingSign(leaseID: matchedLeaseID)
      TokenLog.notice(
        "sign: contactless card absent (slotState=\(slotState.rawValue)) "
          + "- tokenNotFound session=\(sessionID)"
      )
      token.heldSession.release(reason: .signingFailed)
      throw TKError(.tokenNotFound)
    }
    guard token.heldSession.waitForAvailable(timeout: Self.heldSessionWaitSeconds) else {
      promoteCollectedPinForPendingField(token: token, matchedLeaseID: matchedLeaseID)
      PendingSigningState.shared.recordPendingSign(leaseID: matchedLeaseID)
      TokenLog.notice(
        "sign: retained field unavailable before verify (released or expired) - tokenNotFound session=\(sessionID)"
      )
      throw TKError(.tokenNotFound)
    }
  }

  private func promoteCollectedPinForPendingField(
    token: Token,
    matchedLeaseID: UUID?
  ) {
    let rawEntered = collectedPin.flatMap { $0.isEmpty ? nil : $0 }
    let rawLeaseID = collectedPinLeaseID
    let operationID = collectedPinOperationID ?? UUID()
    collectedPin = nil
    collectedPinLeaseID = nil
    collectedPinOperationID = nil
    guard rawLeaseID == matchedLeaseID, let entered = rawEntered else { return }
    let staged = Pin1Memory.shared.stageCandidate(
      digits: entered,
      serial: token.chipSerial,
      operationID: operationID,
      leaseID: matchedLeaseID
    )
    TokenLog.notice(
      "sign: promoted field candidate staged=\(staged) leased=\(matchedLeaseID != nil) "
        + "session=\(sessionID)"
    )
  }

  private func hasAuthorizedPinReady(token: Token, matchedLeaseID: UUID?) -> Bool {
    if let leaseID = matchedLeaseID {
      if Pin1Memory.shared.holdsCandidate(serial: token.chipSerial, leaseID: leaseID) {
        return true
      }
      return collectedPinLeaseID == leaseID
        && collectedPin.map { !$0.isEmpty } == true
    }
    if Pin1Memory.shared.holdsAccepted(serial: token.chipSerial) {
      return true
    }
    if Pin1Memory.shared.holdsCandidate(serial: token.chipSerial, leaseID: nil) {
      return true
    }
    return collectedPinLeaseID == nil && collectedPin.map { !$0.isEmpty } == true
  }

  private func claimAuthorizedPin(
    token: Token,
    matchedLeaseID: UUID?
  ) throws -> AuthorizedPin1 {
    if let leaseID = matchedLeaseID {
      if let leasedCandidate = Pin1Memory.shared.takeCandidate(
        serial: token.chipSerial,
        leaseID: leaseID
      ) {
        TokenLog.trace(
          "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=leasedCandidate authorized=true"
        )
        return AuthorizedPin1(pin1: leasedCandidate, origin: .candidate)
      }
      return try claimCollectedPromptPin(expectedLeaseID: leaseID, token: token)
    }
    if let accepted = Pin1Memory.shared.checkoutAccepted(serial: token.chipSerial) {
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
    return try claimCollectedPromptPin(expectedLeaseID: nil, token: token)
  }

  private func claimCollectedPromptPin(
    expectedLeaseID: UUID?,
    token: Token
  ) throws -> AuthorizedPin1 {
    let rawEntered = collectedPin.flatMap { $0.isEmpty ? nil : $0 }
    let rawLeaseID = collectedPinLeaseID
    collectedPin = nil
    collectedPinLeaseID = nil
    collectedPinOperationID = nil
    if rawLeaseID == expectedLeaseID, let entered = rawEntered, let pin = Pin1(digits: entered) {
      TokenLog.trace(
        "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=prompt authorized=true"
      )
      return AuthorizedPin1(pin1: pin, origin: .prompt)
    }
    throw TKError(.authenticationNeeded)
  }

  /// Runs the field signature and maps every way it can end.
  ///
  /// A personal card signs in the channel its card access number opens;
  /// an organization card opens its own channel with the PIN 1 it spends
  /// (``OrganizationFieldSignature``).
  internal func performedInField(
    token: Token,
    pin1: consuming Pin1,
    origin: AuthorizedPin1.Origin,
    matchedLeaseID: UUID?,
    request: SignRequest
  ) throws -> Data {
    let allowCachedPin1 = matchedLeaseID == nil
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
        // Unreachable: a field token is minted only from a prime.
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
      PendingSigningState.shared.recordPendingSign(leaseID: matchedLeaseID)
      TokenLog.notice(
        "sign: transport timed out - requesting scan via tokenNotFound session=\(sessionID)"
      )
      return TKError(.tokenNotFound)

    case let channelError as SecureMessagingChannel.Failure:
      PendingSigningState.shared.recordPendingSign(leaseID: matchedLeaseID)
      TokenLog.error(
        "sign: secure channel failed (\(channelError)) - requesting scan session=\(sessionID)"
      )
      return TKError(.tokenNotFound)

    case CardOperationError.sessionUnavailable:
      PendingSigningState.shared.recordPendingSign(leaseID: matchedLeaseID)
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
      PendingSigningState.shared.recordPendingSign(leaseID: matchedLeaseID)
      TokenLog.error(
        "sign: transport failure (\(error)) - requesting scan via tokenNotFound session=\(sessionID)"
      )
      return TKError(.tokenNotFound)
    }
  }
}
