// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

/// Every CTK PIN-bearing command obtains fresh retry state first,
/// side-effect-free, and this rule decides whether the operation may proceed.
///
/// One rule for PIN 1, PIN 2, the PUK and the activation PIN: a command
/// that could spend a try is refused at one attempt left (the last
/// attempt) and at an unreadable counter, and sent otherwise. RefineID
/// never spends the last attempt on any card. At no tries left or blocked
/// the command goes to the card: it answers for itself and spends nothing,
/// and the software cannot know which code the holder has in hand, so it
/// does not close a recovery the card would allow. A PUK reported verified
/// carries no count of the try a wrong PUK would spend, so it reads as
/// unreadable (`evaluate(probeOutcome:presenting:)`). Each operation judges
/// the credential it presents, so a reset presents the PUK and is judged
/// on the PUK's counter whatever the PIN it resets shows.
public enum RetryFloor {
  private enum Constants {
    static let minimumAttemptsToProceed: UInt8 = 2
  }

  /// A non-blocked operation proceeds only when at least this many attempts remain
  /// (zero/blocked still proceeds so the card answers truthfully without spending a try).
  public static let minimumAttemptsToProceed: UInt8 = Constants.minimumAttemptsToProceed

  /// Decides from one fresh reading against the card profile's `maximumAttempts`
  /// (five on FINEID, three on Estonian eID).
  ///
  /// Pass nil when the state could not be read or did not parse - the
  /// verdict then fails closed. Any reading above `maximumAttempts` is
  /// impossible for the profile and also fails closed as `.refuseUnreadable`.
  ///
  /// Freshness is the caller's obligation: the reading must come from the
  /// same exclusive card transaction that will carry the PIN command,
  /// immediately before it.
  public static func evaluate(
    freshReading: RetryCount?,
    maximumAttempts: UInt8 = RetryCount.pristineAllowance
  ) -> RetryFloorVerdict {
    guard let reading = freshReading, reading.attemptsRemaining <= maximumAttempts else {
      return .refuseUnreadable
    }
    if !reading.isBlocked, reading.attemptsRemaining < Constants.minimumAttemptsToProceed {
      return .refuseLowAttempts
    }
    return .proceed
  }

  /// Decides from one credential's side-effect-free probe outcome.
  ///
  /// A blocked or invalidated credential proceeds: the card answers the
  /// command for itself and spends nothing.
  ///
  /// A verified answer proceeds: a successful VERIFY resets the
  /// credential's retry counter to its maximum (S1 v4.2 §3.5), so the
  /// probe's `9000` proves a full counter even though it carries no
  /// count. The state is routine on the organization card, whose
  /// credentials are global security data objects (S4-2 v4.0 §4.2):
  /// their verified flag survives re-selecting the application, so
  /// every signature after the first in one session probes as
  /// verified.
  public static func evaluate(
    probeOutcome: RetryProbeOutcome,
    maximumAttempts: UInt8 = RetryCount.pristineAllowance
  ) -> RetryFloorVerdict {
    switch probeOutcome {
    case .remaining(let reading):
      return evaluate(freshReading: reading, maximumAttempts: maximumAttempts)

    case .invalidated, .locked, .verified:
      return .proceed

    case .noInformation, .other:
      return .refuseUnreadable
    }
  }

  /// Decides for the credential `role` presents.
  ///
  /// The rule is the one above. The one reading the credentials differ on
  /// is "verified": it proves a PIN's counter full, but a PUK reported
  /// verified carries no count, so it refuses as unreadable.
  public static func evaluate(
    probeOutcome: RetryProbeOutcome,
    presenting role: CredentialRole,
    maximumAttempts: UInt8 = RetryCount.pristineAllowance
  ) -> RetryFloorVerdict {
    if role == .puk, probeOutcome == .verified {
      return .refuseUnreadable
    }
    return evaluate(probeOutcome: probeOutcome, maximumAttempts: maximumAttempts)
  }
}
