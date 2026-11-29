// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation

extension ReaderSignature {
  /// The wire form of the card's raw signature, checked against the leaf
  /// public key before anything is remembered or returned.
  internal static func checkedWireSignature(
    from raw: Data,
    request: SignRequest,
    token: Token
  ) throws -> Data {
    guard let signature = request.wireSignature(from: raw) else {
      TokenLog.error("sign: raw signature \(raw.count) bytes has wrong shape")
      throw TokenError.signatureMalformed
    }
    guard request.isSatisfied(by: signature, from: token.leafPublicKey) else {
      TokenLog.error("sign: local verify FAILED - card returned a bad signature")
      throw TokenError.signatureMalformed
    }
    TokenLog.info("sign: local verify OK, \(signature.count) wire bytes")
    return signature
  }

  /// Selects the FINEID application, confirms the card is the one the token
  /// was created for, and reads only the retry state of the credential this
  /// operation spends.
  internal static func probePin1OfTokenCard(
    _ operations: CardOperations,
    token: Token
  ) throws -> RetryProbeOutcome {
    TokenLog.info("sign: PIN1 retry-floor probe")
    do {
      return try Pin1Memory.shared.probeReader(operations, serial: token.chipSerial)
    } catch Pin1Memory.ProbeRefusal.wrongCard {
      TokenLog.error("sign: card in the slot is not the token's card")
      throw TokenError.signRefused
    } catch Pin1Memory.ProbeRefusal.retryFloor(let verdict, let outcome) {
      TokenLog.error("sign: PIN1 retry floor refuses (\(verdict)); pin1=\(outcome)")
      throw TokenError.signRefused
    } catch Pin1Memory.ProbeRefusal.heldPinUnconfirmed {
      throw TokenError.authenticationRequired
    }
  }

  /// Remembers a freshly entered PIN only after the card accepted it, and
  /// only when the probe before it permits holding.
  internal static func rememberOnSuccess(
    enteredPin: String?,
    token: Token,
    probe: RetryProbeOutcome,
    pristineAllowance: UInt8
  ) {
    guard
      let entered = enteredPin,
      let accepted = Pin1(digits: entered),
      let acceptance = Pin1Memory.shared.acceptance(
        of: accepted,
        boundTo: Pin1Memory.AcceptanceTarget(
          serial: token.chipSerial,
          owner: token.pin1Owner,
          readerInsertion: token.readerInsertion
        ),
        after: probe,
        pristineAllowance: pristineAllowance
      )
    else {
      return
    }
    Pin1Memory.shared.commit(acceptance)
  }
}
