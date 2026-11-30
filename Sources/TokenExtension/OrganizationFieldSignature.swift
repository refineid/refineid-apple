// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation

/// One authentication signature by an organization card held against the
/// phone, in the field the mint kept open.
///
/// The card opens only with PACE and PIN 1 as the password (FINEID S1
/// v4.0, organizational cards, section 2.1), so the PIN is settled before
/// the card is touched -- the PIN 1 the card accepted before, the staged
/// candidate, or the one just typed -- and the signature runs its own PACE
/// on the plain channel the mint held, through the same opening the
/// reader path uses (``OrganizationCardOpening/pin1(over:entered:serial:records:)``):
/// the retry floor and the held PIN 1 rule decide on the state MSE:Set AT
/// reports, before the card takes a try, and a refused PIN is never sent
/// again. A completed PACE counts as PIN 1 verified, so no VERIFY is sent.
/// The chip serial is read in the channel and must be the prime's before
/// the card signs, and the signature is checked against the prime's
/// certificate before it is returned.
internal struct OrganizationFieldSignature {
  /// The token this signature belongs to.
  private let token: Token

  internal init(token: Token) {
    self.token = token
  }

  /// Opens the card with the PIN 1 `origin` names and signs `request`.
  ///
  /// The accepted PIN 1 is taken from memory by the opening itself, which
  /// checks it against the card's state first; a candidate or a typed PIN
  /// is sent as typed.
  internal func perform(
    pin1: consuming Pin1,
    origin: AuthorizedPin1.Origin,
    policy: FieldSignature.Policy,
    request: SignRequest
  ) throws -> FieldSignature.Outcome {
    guard OrganizationCardSupport.isEnabled else {
      throw TokenError.organizationUnsupported
    }
    let serial = token.chipSerial
    let entered: Pin1?
    if origin == .acceptedMemory, policy.allowCachedPin1 {
      _ = consume pin1
      entered = nil
    } else {
      entered = .some(consume pin1)
    }
    // The lease holds the channel's lock until the signature returns.
    let lease = try token.heldSession.plainChannel()
    defer { _ = lease.channel }
    try policy.beforePinCommand()
    let opening = try openChannel(
      over: lease.channel,
      entered: entered,
      origin: origin,
      policy: policy
    )
    let signature = try sign(request, in: opening.opened.operations, policy: policy)
    if policy.allowCachedPin1, let acceptance = opening.acceptance {
      Pin1Memory.shared.commit(acceptance, after: opening.opened.pinState)
    } else if origin == .candidate {
      Pin1Memory.shared.clearCandidate(serial: serial)
    }
    return FieldSignature.Outcome(
      signature: signature,
      verifiedEnteredPin: opening.usedEnteredPin
        && (origin == .leasedCandidate || origin == .prompt)
    )
  }

  /// Opens the organization card channel and translates transport/PACE failures.
  private func openChannel(
    over channel: any CardChannel,
    entered: consuming Pin1?,
    origin: AuthorizedPin1.Origin,
    policy: FieldSignature.Policy
  ) throws -> OrganizationCardOpening.Pin1Opening {
    let serial = token.chipSerial
    do {
      return try OrganizationCardOpening.pin1(
        over: channel,
        entered: entered,
        serial: serial,
        records: OrganizationCardOpening.Pin1Records(
          memory: Pin1Memory.shared,
          rejected: CredentialMemory.rejectedPins,
          owner: token.pin1Owner,
          contactlessEpoch: token.contactlessEpoch,
          allowCachedPin1: policy.allowCachedPin1
        )
      )
    } catch OrganizationCardOpening.Pin1Unsettled.entryRequired {
      throw TokenError.authenticationRequired
    } catch OrganizationCardOpening.Pin1Unsettled.knownRejected {
      throw TokenError.pinAlreadyRejected
    } catch let failure as PaceEstablishment.Failure {
      // A handshake that broke part way may have spent a try the card
      // returns only on completion: drop ONLY an unleased candidate.
      if origin == .candidate { Pin1Memory.shared.clearCandidate(serial: serial) }
      let refusal = OrganizationSignature.refusal(failure, pin: .pin1)
      throw refusal is PaceEstablishment.Failure ? TokenError.signRefused : refusal
    } catch let error as SecureMessagingChannel.Failure {
      if origin == .candidate { Pin1Memory.shared.clearCandidate(serial: serial) }
      throw error
    } catch {
      if origin == .candidate { Pin1Memory.shared.clearCandidate(serial: serial) }
      throw TokenError.cardCommandOutcomeUncertain
    }
  }

  /// The chip serial checked, then the signature, checked against the
  /// prime's certificate.
  private func sign(
    _ request: SignRequest,
    in operations: CardOperations,
    policy: FieldSignature.Policy
  ) throws -> Data {
    guard try operations.readChipSerial() == token.chipSerial else {
      TokenLog.error("sign: card in the field is not the token's card")
      throw TokenError.signRefused
    }
    try policy.beforeSignCommand()
    let raw: Data
    do {
      raw = try operations.computeAuthenticationSignature(
        overDigest: request.digest,
        algorithm: request.algorithm,
        expectedSignatureLength: request.expectedSignatureLength
      )
    } catch let error as SecureMessagingChannel.Failure {
      throw error
    } catch CardOperationError.sessionUnavailable {
      throw TokenError.cardCommandOutcomeUncertain
    } catch let error as CardOperationError {
      throw error
    } catch {
      throw TokenError.cardCommandOutcomeUncertain
    }
    guard
      let signature = request.wireSignature(from: raw),
      request.isSatisfied(by: signature, from: token.leafPublicKey)
    else {
      throw TokenError.signatureMalformed
    }
    return signature
  }
}
