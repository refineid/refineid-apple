// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Pure token-extension authorization policy mapping a lease-directory snapshot
/// and prompt ceremony binding into explicit fresh-PIN, terminated, fail-closed
/// indeterminate, or ordinary mTLS dispositions.
public enum WebEidTokenSignPolicy {
  /// Policy decision for one incoming signing request.
  public enum Disposition: Equatable, Sendable {
    /// Lease directory inspection was incomplete/corrupt or another unrelated
    /// active lease exists; fail closed without spending a PIN or signing.
    case indeterminate

    /// Digest matched one unique, live, active Web eID ceremony lease.
    case matched(WebEidFreshPinLease)

    /// Digest matched a lease that was revoked, already consumed, or expired;
    /// abort immediately with zero PIN-bearing or signing commands.
    case terminated

    /// No active, matching terminated, or unreadable lease exists; ordinary
    /// mTLS rules apply.
    case unleased

    /// Whether cached accepted PIN 1 reuse and acceptance commit are permitted.
    public var allowsCachedPin1: Bool {
      self == .unleased
    }

    /// Whether unleased NFC candidate checkout and staging are permitted.
    public var allowsUnleasedCandidate: Bool {
      self == .unleased
    }

    /// Matched live lease when `self` is `.matched`, otherwise `nil`.
    public var matchedLease: WebEidFreshPinLease? {
      if case .matched(let lease) = self { return lease }
      return nil
    }
  }

  /// Evaluates `snapshot` into an explicit token-side signing disposition.
  public static func evaluate(
    snapshot: WebEidFreshPinLeaseStore.ActiveLeaseSnapshot
  ) -> Disposition {
    if snapshot.matchedTerminatedLease {
      return .terminated
    }
    if snapshot.hasIncompleteInspection {
      return .indeterminate
    }
    if let lease = snapshot.matchedLease, snapshot.activeLeaseIDs.count == 1 {
      return .matched(lease)
    }
    if snapshot.hasActiveLease {
      return .indeterminate
    }
    return .unleased
  }

  /// Whether a PIN prompt bound at sheet completion (`binding`) is eligible to
  /// authorize `disposition`.
  ///
  /// A matched Web eID lease accepts ONLY a prompt bound to that exact
  /// `leaseID`; an unleased mTLS request accepts ONLY an `.unleased` prompt;
  /// `.indeterminate`, `.terminated`, and `.ambiguous` prompts ALWAYS fail
  /// closed so an ambiguous prompt can never trigger card commands.
  public static func acceptsPrompt(
    _ binding: WebEidTokenPromptBinding,
    for disposition: Disposition
  ) -> Bool {
    switch disposition {
    case .matched(let lease):
      if case .lease(let leaseID, _) = binding {
        return leaseID == lease.leaseID
      }
      return false

    case .unleased:
      return binding == .unleased

    case .indeterminate, .terminated:
      return false
    }
  }

  /// Builds a positive fresh-PIN confirmation receipt only when `disposition`
  /// is `.matched`, `signingDigest` matches that lease, AND the card actually
  /// verified a fresh PIN bound to that exact lease.
  public static func makeReceiptIfEligible(
    disposition: Disposition,
    verifiedFreshBoundPin: Bool,
    signingDigest: Data,
    signature: Data,
    certificateSHA256: Data
  ) -> WebEidFreshPinReceipt? {
    guard
      verifiedFreshBoundPin,
      case .matched(let lease) = disposition,
      lease.matches(signingDigest: signingDigest)
    else {
      return nil
    }
    return WebEidFreshPinReceipt(
      leaseID: lease.leaseID,
      signingDigest: signingDigest,
      signature: signature,
      certificateSHA256: certificateSHA256
    )
  }
}
