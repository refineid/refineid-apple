// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation

/// One signature made through the contactless interface, in the order the
/// field allows.
///
/// Contactless operations use the secure channel established for this powered
/// field. Primed identity material avoids certificate and serial reads during
/// signing. Field loss invalidates the channel and requires a fresh PACE run.
internal struct FieldSignature {
  /// Per-ceremony cache permission and pre-command lease revalidation guards.
  internal struct Policy {
    internal let allowCachedPin1: Bool
    internal let beforePinCommand: () throws -> Void
    internal let beforeSignCommand: () throws -> Void
  }

  /// Completed contactless signature paired with proof of whether a freshly
  /// entered PIN was actually verified on card for this ceremony.
  internal struct Outcome {
    internal let signature: Data
    internal let verifiedEnteredPin: Bool
  }

  /// The token this signature belongs to, and the source of everything
  /// the prime already read: the leaf public key and the card serial.
  private let token: Token

  /// The primed card access number PACE opens the card with.
  private let accessNumber: CardAccessNumber

  internal init(token: Token, accessNumber: CardAccessNumber) {
    self.token = token
    self.accessNumber = accessNumber
  }

  /// Probes the PIN1 counter and admits the PIN, or refuses before VERIFY.
  ///
  /// The probe first decides holding (``Pin1Memory/probeField(_:serial:spending:)``):
  /// a failed read or a reading that forbids holding drops the accepted value
  /// at once, before any verdict. The retry floor then refuses a counter it
  /// cannot spend. Last, a value reused from the dropped memory is not sent:
  /// the holder is asked instead. Returns the probe.
  private func admit(
    _ operations: CardOperations,
    origin: AuthorizedPin1.Origin
  ) throws -> RetryProbeOutcome {
    let spending: PinAdmission.Spending =
      origin == .acceptedMemory ? .heldPin1 : .entered
    do {
      return try Pin1Memory.shared.probeField(
        operations, serial: token.chipSerial, spending: spending)
    } catch Pin1Memory.ProbeRefusal.retryFloor(let verdict, _) {
      TokenLog.error("sign: PIN1 retry floor refuses (\(verdict))")
      throw TokenError.signRefused
    } catch Pin1Memory.ProbeRefusal.heldPinUnconfirmed {
      TokenLog.info("sign: PIN1 counter not pristine; reused PIN1 dropped, asking the holder")
      throw TokenError.authenticationRequired
    } catch Pin1Memory.ProbeRefusal.wrongCard {
      throw TokenError.signRefused
    }
  }

  /// Establishes the contactless channel and signs `request` in it.
  ///
  /// The PIN is spent exactly once. There is deliberately no fresh-card
  /// fallback here: once ctkd's field has ended, opening another session
  /// merely waits through `TKError -7` and cannot continue the original
  /// PACE channel. A PACE authentication-token mismatch is cryptographic
  /// proof that the stored CAN cannot open the presented card, so it revokes
  /// this automatic identity rather than leaving a mintable broken token.
  internal func perform(
    pin1: consuming Pin1,
    origin: AuthorizedPin1.Origin,
    policy: Policy,
    request: SignRequest
  ) throws -> Outcome {
    // Claim the channel for this powered field, preparing it if the hold was
    // passive. A lease serializes the secure-messaging counter across signatures.
    do {
      let lease = try token.heldSession.preparedChannel(
        accessNumber: accessNumber,
        prefersEstonian2018: token.cardNumbering == .estonian2018
      )
      defer { _ = lease.channel }
      let operations = CardOperations(
        channel: lease.channel,
        numbering: lease.cardNumbering ?? token.cardNumbering
      )
      let signature = try sign(
        using: operations,
        pin1: pin1,
        origin: origin,
        policy: policy,
        request: request
      )
      return Outcome(
        signature: signature,
        verifiedEnteredPin: origin == .leasedCandidate || origin == .prompt
      )
    } catch PaceEstablishment.Failure.authenticationTokenMismatch {
      token.revokeAutomaticIdentityAfterCanRejection()
      throw TokenError.primeMissing
    } catch PaceEstablishment.Failure.cardRejected(.authenticationFailed) {
      token.revokeAutomaticIdentityAfterCanRejection()
      throw TokenError.primeMissing
    }
  }

  /// The PIN1 retry floor, VERIFY PIN1 and the on-card signature, inside
  /// the PACE channel.
  private func sign(
    using operations: CardOperations,
    pin1: consuming Pin1,
    origin: AuthorizedPin1.Origin,
    policy: Policy,
    request: SignRequest
  ) throws -> Data {
    let serial = token.chipSerial
    let fingerprint = pin1.fingerprint(boundTo: serial)
    if CredentialMemory.rejectedPins.isKnownRejected(fingerprint) {
      throw TokenError.pinAlreadyRejected
    }
    let probe = try admit(operations, origin: origin)
    let acceptance: Pin1Memory.Acceptance? =
      policy.allowCachedPin1
      ? Pin1Memory.shared.acceptance(
        of: pin1,
        boundTo: Pin1Memory.AcceptanceTarget(
          serial: serial,
          owner: token.pin1Owner,
          contactlessEpoch: token.contactlessEpoch
        ),
        after: probe,
        pristineAllowance: operations.pristineRetryAllowance
      )
      : nil
    try policy.beforePinCommand()
    try verifyFieldPin1(
      operations: operations,
      pin1: pin1,
      fingerprint: fingerprint,
      origin: origin
    )
    if origin == .candidate {
      Pin1Memory.shared.clearCandidate(serial: serial)
    }
    try policy.beforeSignCommand()
    let raw = try computeSignature(using: operations, request: request)
    guard
      let signature = request.wireSignature(from: raw),
      request.isSatisfied(by: signature, from: token.leafPublicKey)
    else {
      throw TokenError.signatureMalformed
    }
    if let acceptance {
      Pin1Memory.shared.commit(acceptance)
    }
    return signature
  }

  private func computeSignature(using operations: CardOperations, request: SignRequest) throws
    -> Data
  {
    do {
      return try operations.computeAuthenticationSignature(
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
      // PSO:CDS was dispatched; any transport loss has an uncertain card
      // outcome, so fail closed instead of recording a retap.
      throw TokenError.cardCommandOutcomeUncertain
    }
  }

  private func verifyFieldPin1(
    operations: CardOperations,
    pin1: consuming Pin1,
    fingerprint: PinFingerprint,
    origin: AuthorizedPin1.Origin
  ) throws {
    do {
      try operations.verifyPin1(pin1.consumeForSingleTransmission())
    } catch CardOperationError.pinRejected {
      token.forgetPinAfterRefusal(fingerprint: fingerprint)
      throw TokenError.pinRejected
    } catch CardOperationError.pinBlocked {
      token.forgetPinAfterRefusal(fingerprint: fingerprint)
      throw TokenError.signRefused
    } catch CardOperationError.credentialInvalidated {
      TokenLog.error("sign: PIN1 invalidated")
      throw TokenError.signRefused
    } catch let error as SecureMessagingChannel.Failure {
      if origin == .candidate { Pin1Memory.shared.clearCandidate(serial: token.chipSerial) }
      throw error
    } catch {
      if origin == .candidate { Pin1Memory.shared.clearCandidate(serial: token.chipSerial) }
      throw TokenError.cardCommandOutcomeUncertain
    }
  }
}
