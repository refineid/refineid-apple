// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

/// Whether the card's counter lets a signature send its PIN, decided from
/// the probe that precedes the PIN-bearing command.
///
/// The retry floor (``RetryFloor``) refuses a PIN at one attempt
/// left and at an unreadable counter, and lets an entered PIN through
/// otherwise: at no tries left or blocked the card answers for itself and
/// spends nothing. A held PIN 1 is narrower: it is sent only while the
/// counter shows no refusal since the card accepted it, which is the full
/// allowance or a verified answer (``Pin1Retention``). Any other counter
/// means someone has been wrong on this card, so the held value is not
/// sent and the holder is asked instead (RAPP v26.11.8 §11 item 2), or, at
/// a counter that shows the PIN blocked, told so from this reading.
public enum PinAdmission: Equatable, Sendable {
  /// A held PIN 1 is not sent for a credential the probe shows blocked.
  case credentialBlocked

  /// A held PIN 1 is not sent for reference data the probe shows
  /// invalidated.
  case credentialInvalidated

  /// The counter shows a refusal since the held PIN 1 was accepted.
  case heldPin1Unconfirmed

  /// The PIN may be sent.
  case proceed

  /// The retry floor refuses the counter.
  case retryFloor(RetryFloorVerdict)

  /// Where the PIN about to be sent comes from.
  public enum Spending: Equatable, Sendable {
    /// Typed by the holder for this operation.
    case entered
    /// PIN 1 held from an earlier operation the card accepted.
    case heldPin1
  }

  /// Decides from one fresh probe of the credential the PIN is checked as,
  /// under the FINEID five-try pristine allowance.
  public init(probe: RetryProbeOutcome, spending: Spending) {
    self.init(
      probe: probe,
      spending: spending,
      pristineAllowance: RetryCount.pristineAllowance
    )
  }

  /// Decides from one fresh probe of the credential the PIN is checked as,
  /// under the card's `pristineAllowance`.
  public init(
    probe: RetryProbeOutcome,
    spending: Spending,
    pristineAllowance: UInt8
  ) {
    switch probe {
    case .locked:
      self = spending == .entered ? .proceed : .credentialBlocked

    case .invalidated:
      self = spending == .entered ? .proceed : .credentialInvalidated

    case .remaining(let count) where count.isBlocked:
      self = spending == .entered ? .proceed : .credentialBlocked

    case .remaining, .verified:
      let verdict = RetryFloor.evaluate(
        probeOutcome: probe,
        maximumAttempts: pristineAllowance
      )
      if verdict != .proceed {
        self = .retryFloor(verdict)
      } else if spending == .heldPin1,
        !Pin1Retention.permitsHolding(after: probe, allowance: pristineAllowance)
      {
        self = .heldPin1Unconfirmed
      } else {
        self = .proceed
      }

    case .noInformation, .other:
      self = .retryFloor(.refuseUnreadable)
    }
  }
}
