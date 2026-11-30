// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit

/// Creates signing sessions and retains a time-limited contactless card field.
extension Token {
  // The @objc requirement is throwing; keep `throws` for the bridge.
  // swiftlint:disable:next unneeded_throws_rethrows
  internal func createSession(_: TKToken) throws -> TKTokenSession {
    // Which interface this card is on is the useful half: it says which
    // sign path is about to run. `TKToken` publishes no instance
    // identifier to name it with.
    TokenLog.info(
      "createSession: session requested, token=\(tokenID) interface=\(interface)")
    return TokenSession(token: self)
  }

  /// Takes a card session now and keeps it, so the signature that
  /// follows still has a live field.
  ///
  /// A signing-field contactless mint calls this and nothing else does;
  /// the one-time registration field deliberately stays passive. On the
  /// system-driven signing path the slot that minted this token has ended
  /// by the time the signature is asked for, and a fresh `beginSession`
  /// then fails with `TKError -7`; this one session carries the mint, the
  /// PACE run and the signature.
  ///
  /// Best effort by design: a token that could not hold a session is
  /// still perfectly usable wherever the card stays present, so a
  /// failure here is swallowed rather than failing the mint.
  internal func holdSession(on smartCard: TKSmartCard, isPendingSign: Bool) {
    guard heldSession.current == nil else { return }
    let channel = SmartCardChannel(smartCard, waits: .nearField)
    do {
      try channel.beginSession()
    } catch {
      TokenLog.info("Token.holdSession: no session retained (\(error))")
      return
    }
    heldSession.retain(channel)
    TokenLog.trace(
      "field: token=\(tokenID) hold=\(heldSession.diagnosticIdentifier) channel=\(channel.channelID) "
        + "pendingSign=\(isPendingSign)")
    if isPendingSign, let accessNumber = unsealing.accessNumber {
      heldSession.startPACE(
        with: accessNumber,
        prefersEstonian2018: cardNumbering == .estonian2018
      )
    }
    if !isPendingSign {
      TokenLog.trace("field: discovery hold; PACE deferred until sign token=\(tokenID)")
      heldSession.scheduleActivityTimeout()
    }
  }

  /// Releases the held session when the card is gone, and the PIN 1 held
  /// for the card unless it outlives the token
  /// (``CardInterface/keepsPin1BeyondToken``).
  ///
  /// A missing or empty slot invalidates the hold. Transitional slot states leave an
  /// active operation intact until the slot confirms disappearance.
  internal func observeSlotState(of smartCard: TKSmartCard) {
    slotStateObservation = smartCard.slot.observe(\.state, options: [.new]) {
      [
        held = heldSession, serial = chipSerial, owner = pin1Owner,
        keepsPin1 = interface.keepsPin1BeyondToken,
        insertion = readerInsertion, id = tokenID
      ] observed, change in
      let state = change.newValue ?? observed.state
      TokenLog.trace("slotState: token=\(id) state=\(state)")
      if let channel = held.current as? SmartCardChannel {
        TokenLog.trace(
          "slotProgress: token=\(id) state=\(state.rawValue) channel=\(channel.channelID) "
            + channel.exchangeProgressSnapshot)
      }
      guard state == .missing || state == .empty else { return }
      held.release(reason: state == .missing ? .slotMissing : .cardRemoved)
      if !keepsPin1 {
        if let insertion {
          Pin1Memory.shared.clear(serial: serial, forReaderInsertion: insertion)
        } else {
          Pin1Memory.shared.clear(serial: serial, ownedBy: owner)
        }
      }
    }
  }
}
