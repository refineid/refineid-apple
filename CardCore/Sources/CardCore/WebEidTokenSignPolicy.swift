// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Pure token-extension authorization policy mapping a lease-directory snapshot
/// into explicit fresh-PIN, revocation, fail-closed indeterminate, or ordinary
/// mTLS dispositions.
public enum WebEidTokenSignPolicy {
  /// Policy decision for one incoming signing request.
  public enum Disposition: Equatable, Sendable {
    /// Lease directory inspection was incomplete/corrupt or another unrelated
    /// active lease exists; suppress cached PIN and unleased candidate reuse.
    case indeterminate

    /// Digest matched one unique, live, non-revoked Web eID ceremony lease.
    case matched(WebEidFreshPinLease)

    /// Digest matched a lease that Safari explicitly cancelled or timed out.
    case revoked

    /// No active, revoked, or unreadable lease exists; ordinary mTLS rules apply.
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
    if snapshot.matchedRevokedLease {
      return .revoked
    }
    if snapshot.hasIncompleteInspection {
      return .indeterminate
    }
    if let lease = snapshot.matchedLease {
      return .matched(lease)
    }
    if snapshot.hasActiveLease {
      return .indeterminate
    }
    return .unleased
  }

  /// Builds a positive fresh-PIN confirmation receipt only when `disposition`
  /// is `.matched` AND the signature used a freshly entered/leased PIN (never
  /// cached PIN reuse).
  public static func makeReceiptIfEligible(
    disposition: Disposition,
    usedFreshPin: Bool,
    signingDigest: Data,
    signature: Data,
    certificateSHA256: Data
  ) -> WebEidFreshPinReceipt? {
    guard usedFreshPin, case .matched(let lease) = disposition else {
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
