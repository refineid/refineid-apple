// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation
import Security

/// One signature taken through a reader, contact or contactless.
///
/// The counterpart of ``FieldSignature``, and the difference between
/// them is time rather than secrecy. Both may run inside a PACE channel;
/// only this one can afford to look at the card first. A reader holds
/// its field for as long as the work takes, so a signature here reads the
/// serial and PIN1 retry counter before it does anything irreversible.
/// PIN2 and PUK are unrelated to authentication and stay off this path.
/// A PIN the card accepts is held in ``Pin1Memory`` and reused until the
/// card or reader leaves, while the card's PIN1 counter stays at its
/// full allowance (``Pin1Retention``).
///
/// A card held against a phone gets none of that: the system ends the
/// slot about two seconds after the mint, so ``FieldSignature`` asks for
/// the PIN before touching the card and reads nothing it was not
/// already given.
internal enum ReaderSignature {
  /// Per-operation PIN entry, cache-reuse policy, and pre-command lease guards.
  internal struct PinPolicy {
    internal let enteredPin: String?
    internal let allowCachedPin1: Bool
    internal let beforePinCommand: () throws -> Void
    internal let beforeSignCommand: () throws -> Void

    internal static func unguarded() {
      // No active lease guard for ordinary mTLS signing.
    }
  }

  /// Completed signature paired with proof of whether an entered fresh PIN was
  /// actually verified on card (never cached reuse or an already-verified session).
  internal struct Outcome {
    internal let signature: Data
    internal let verifiedEnteredPin: Bool
  }

  /// Unseals the channel if the card asks for it, then signs in it.
  ///
  /// An organization card on the antenna takes its own path: PIN 1 opens
  /// its channel, so the PIN is settled before the card is touched
  /// (``OrganizationSignature``).
  internal static func perform(
    in channel: SmartCardChannel,
    unsealingWith unsealing: CardUnsealing,
    pinPolicy: PinPolicy,
    request: SignRequest,
    token: Token
  ) throws -> Outcome {
    if case .organizationPin = unsealing {
      return try OrganizationSignature.authenticate(
        on: channel,
        pinPolicy: pinPolicy,
        request: request,
        token: token
      )
    }
    let operations: CardOperations
    do {
      operations = try Self.unsealed(
        channel,
        with: unsealing.accessNumber,
        cardNumbering: token.cardNumbering
      )
    } catch PaceEstablishment.Failure.authenticationTokenMismatch {
      token.revokeAutomaticIdentityAfterCanRejection()
      throw TokenError.primeMissing
    } catch PaceEstablishment.Failure.cardRejected(.authenticationFailed) {
      token.revokeAutomaticIdentityAfterCanRejection()
      throw TokenError.primeMissing
    } catch {
      Pin1Memory.shared.clearAccepted(serial: token.chipSerial)
      throw error
    }
    return try Self.performSign(
      operations: operations,
      pinPolicy: pinPolicy,
      request: request,
      token: token
    )
  }

  /// The card session to work in: a plain one for a contact card, or a
  /// PACE-secured one for a card on an antenna.
  ///
  /// Internal, not private: ``QualifiedSignature`` unseals the same way.
  internal static func unsealed(
    _ channel: SmartCardChannel,
    with accessNumber: CardAccessNumber?,
    cardNumbering: CredentialReferenceSet?
  ) throws -> CardOperations {
    guard let accessNumber else {
      return CardOperations(channel: channel, numbering: cardNumbering)
    }
    let started = ContinuousClock.now
    let (_, operations) = try CardOperations.openCanSecureChannel(
      over: channel,
      accessNumber: accessNumber,
      prefersEstonian2018: cardNumbering == .estonian2018,
      diagnostic: nil
    )
    TokenLog.info(
      "sign: PACE ok ms="
        + TraceTiming.milliseconds(started.duration(to: ContinuousClock.now))
    )
    return operations
  }

  /// The PIN to spend: freshly entered, or reused from the card-bound
  /// memory, or none -- in which case the system is asked to prompt.
  ///
  /// Accepted-PIN memory is bound to the chip serial and lives only in
  /// process memory, never in storage (RAPP v26.11.8 §11 item 2); a miss
  /// asks the holder again.
  internal static func pin(
    entered: String?,
    allowCachedPin1: Bool,
    serial: ChipSerial,
    readerInsertion: Pin1Memory.ReaderInsertion?
  ) throws -> Pin1 {
    if let entered {
      guard let built = Pin1(digits: entered) else {
        throw TokenError.pinFormatInvalid
      }
      return built
    }
    if allowCachedPin1,
      let cached = Self.checkoutReaderAccepted(serial: serial, insertion: readerInsertion)
    {
      TokenLog.info("sign: reusing accepted PIN1 - no prompt")
      return cached
    }
    throw TokenError.authenticationRequired
  }

  private static func checkoutReaderAccepted(
    serial: ChipSerial,
    insertion: Pin1Memory.ReaderInsertion?
  ) -> Pin1? {
    guard let insertion else { return nil }
    return Pin1Memory.shared.checkoutAccepted(serial: serial, forReaderInsertion: insertion)
  }

  /// The full contact sign flow, inside the caller's exclusive session.
  ///
  /// Fully synchronous: CTK calls `sign` on ctkd's own thread and the card
  /// is a blocking device, so the whole chain runs straight through with no
  /// `Task`/`await` (the async bridge hung here). Mirrors the reference.
  private static func performSign(
    operations: CardOperations,
    pinPolicy: PinPolicy,
    request: SignRequest,
    token: Token
  ) throws -> Outcome {
    let serial = token.chipSerial
    let pin1Outcome = try Self.probePin1OfTokenCard(operations, token: token)
    let raw: Data
    let verifiedEnteredPin: Bool
    if pinPolicy.allowCachedPin1,
      pinPolicy.enteredPin == nil,
      pin1Outcome == .verified,
      let cachedPin = Self.checkoutReaderAccepted(serial: serial, insertion: token.readerInsertion)
    {
      raw = try Self.signAssumingVerifiedSession(
        operations: operations,
        cachedPin: cachedPin,
        pinPolicy: pinPolicy,
        request: request,
        token: token
      )
      verifiedEnteredPin = false
    } else {
      let pin1 = try Self.pin(
        entered: pinPolicy.enteredPin,
        allowCachedPin1: pinPolicy.allowCachedPin1,
        serial: serial,
        readerInsertion: token.readerInsertion
      )
      raw = try Self.verifyAndComputeSignature(
        operations: operations,
        pin1: pin1,
        pinPolicy: pinPolicy,
        request: request,
        token: token
      )
      verifiedEnteredPin = pinPolicy.enteredPin != nil
    }
    let signature = try Self.checkedWireSignature(from: raw, request: request, token: token)
    if pinPolicy.allowCachedPin1 {
      Self.rememberOnSuccess(
        enteredPin: pinPolicy.enteredPin,
        token: token,
        probe: pin1Outcome,
        pristineAllowance: operations.pristineRetryAllowance
      )
    }
    return Outcome(signature: signature, verifiedEnteredPin: verifiedEnteredPin)
  }

  private static func signAssumingVerifiedSession(
    operations: CardOperations,
    cachedPin: consuming Pin1,
    pinPolicy: PinPolicy,
    request: SignRequest,
    token: Token
  ) throws -> Data {
    do {
      TokenLog.info("sign: session already verified; skipping redundant VERIFY PIN1")
      return try operations.computeAuthenticationSignature(
        overDigest: request.digest,
        algorithm: request.algorithm,
        expectedSignatureLength: request.expectedSignatureLength
      )
    } catch CardOperationError.signRejected(let statusWord)
      where statusWord == .securityNotSatisfied
    {
      TokenLog.info("sign: card reported security not satisfied; falling back to VERIFY PIN1")
      let fallbackPolicy = PinPolicy(
        enteredPin: nil,
        allowCachedPin1: pinPolicy.allowCachedPin1,
        beforePinCommand: pinPolicy.beforePinCommand,
        beforeSignCommand: pinPolicy.beforeSignCommand
      )
      return try Self.verifyAndComputeSignature(
        operations: operations,
        pin1: cachedPin,
        pinPolicy: fallbackPolicy,
        request: request,
        token: token
      )
    }
  }

  /// Verifies PIN1 on card and computes the authentication signature, checking
  /// lease liveness immediately before BOTH the PIN command and PSO:CDS.
  private static func verifyAndComputeSignature(
    operations: CardOperations,
    pin1: consuming Pin1,
    pinPolicy: PinPolicy,
    request: SignRequest,
    token: Token
  ) throws -> Data {
    let fingerprint = pin1.fingerprint(boundTo: token.chipSerial)
    guard !CredentialMemory.rejectedPins.isKnownRejected(fingerprint) else {
      TokenLog.error("sign: PIN already rejected this session - refusing to resend")
      throw TokenError.pinAlreadyRejected
    }

    try pinPolicy.beforePinCommand()
    TokenLog.info("sign: verifying PIN1")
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
    }

    try pinPolicy.beforeSignCommand()
    TokenLog.info("sign: PIN1 verified; MSE:SET + PSO:HASH + PSO:CDS")
    return try operations.computeAuthenticationSignature(
      overDigest: request.digest,
      algorithm: request.algorithm,
      expectedSignatureLength: request.expectedSignatureLength
    )
  }
}
