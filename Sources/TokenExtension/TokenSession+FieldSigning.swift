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

    // The first on-demand token publishes its identity without opening PACE.
    // Resolve the missing PIN first so CryptoTokenKit can show its secure sheet.
    // The next sign call then requests a fresh field with the entered PIN ready.
    let authorizationStarted = ContinuousClock.now
    let authorized = try resolveAuthorizedPin(token: token)
    let origin = authorized.origin
    let pin1 = authorized.pin1
    TokenLog.trace(
      "sign: authorization elapsedMs="
        + TraceTiming.milliseconds(authorizationStarted.duration(to: ContinuousClock.now))
        + " session=\(sessionID)"
    )

    // When approval of the certificate is requested, the prior contactless field
    // from the discovery/selection phase is expected to be gone before approval appears.
    // If the card is not physically in the slot or the retained session has already ended,
    // immediately mark a pending sign, release stale state, and throw tokenNotFound so ctkd
    // prompts the user without delay.
    let slotState = token.smartCard.slot.state
    guard slotState == .validCard, token.heldSession.isAvailable else {
      PendingSigningState.shared.recordPendingSign()
      TokenLog.notice(
        "sign: contactless card absent (slotState=\(slotState.rawValue)) "
          + "- tokenNotFound session=\(sessionID)"
      )
      token.heldSession.release(reason: .signingFailed)
      throw TKError(.tokenNotFound)
    }

    guard token.heldSession.waitForAvailable(timeout: Self.heldSessionWaitSeconds) else {
      PendingSigningState.shared.recordPendingSign()
      TokenLog.notice(
        "sign: retained field unavailable before verify (released or expired) - tokenNotFound session=\(sessionID)"
      )
      throw TKError(.tokenNotFound)
    }

    return try performedInField(token: token, pin1: pin1, origin: origin, request: request)
  }

  private func resolveAuthorizedPin(token: Token) throws -> AuthorizedPin1 {
    FreshPinRequirement.shared.consumeAndEnforce(on: Pin1Memory.shared)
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
    let entered = collectedPin.flatMap { $0.isEmpty ? nil : $0 }
    collectedPin = nil
    if let entered, let pin = Pin1(digits: entered) {
      TokenLog.trace(
        "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=prompt authorized=true"
      )
      return AuthorizedPin1(pin1: pin, origin: .prompt)
    }
    TokenLog.trace(
      "sign: session=\(sessionID) token=\(token.tokenID) pin1 source=none authorized=false"
    )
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
    request: SignRequest
  ) throws -> Data {
    do {
      switch token.unsealing {
      case .cardAccessNumber(let accessNumber):
        return try FieldSignature(token: token, accessNumber: accessNumber)
          .perform(pin1: pin1, origin: origin, request: request)

      case .organizationPin:
        return try OrganizationFieldSignature(token: token)
          .perform(pin1: pin1, origin: origin, request: request)

      case .plain:
        // Unreachable: a field token is minted only from a prime.
        throw TKError(.authenticationNeeded)
      }
    } catch {
      throw mapFieldFailure(error, token: token)
    }
  }

  private func mapFieldFailure(
    _ error: any Error,
    token: Token
  ) -> any Error {
    token.heldSession.release(reason: .signingFailed)
    switch error {
    case SmartCardChannel.TransportError.responseTimedOut:
      PendingSigningState.shared.recordPendingSign()
      TokenLog.notice(
        "sign: transport timed out - requesting scan via tokenNotFound session=\(sessionID)"
      )
      return TKError(.tokenNotFound)

    case let channelError as SecureMessagingChannel.Failure:
      PendingSigningState.shared.recordPendingSign()
      TokenLog.error(
        "sign: secure channel failed (\(channelError)) - requesting scan session=\(sessionID)"
      )
      return TKError(.tokenNotFound)

    case CardOperationError.sessionUnavailable:
      PendingSigningState.shared.recordPendingSign()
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
      PendingSigningState.shared.recordPendingSign()
      TokenLog.error(
        "sign: transport failure (\(error)) - requesting scan via tokenNotFound session=\(sessionID)"
      )
      return TKError(.tokenNotFound)
    }
  }
}
