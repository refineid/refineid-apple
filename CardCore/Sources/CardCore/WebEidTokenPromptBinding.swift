// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Cryptographic-ceremony binding captured across a PIN sheet's `beginAuth` and
/// `finish` callbacks so a PIN entered for one operation can never authorize or
/// produce a fresh-PIN receipt for a different Web eID ceremony.
public enum WebEidTokenPromptBinding: Equatable, Sendable {
  /// Inspection was incomplete, multiple leases overlapped, or the active lease
  /// changed between `beginAuth` and `finish`; ineligible for any Web eID lease.
  case ambiguous

  /// Bound unambiguously to the sole active Web eID lease present at both
  /// `beginAuth` and `finish`.
  case lease(leaseID: UUID, expiresAt: Date)

  /// No active Web eID lease existed at either `beginAuth` or `finish`.
  case unleased

  /// Derives the ceremony binding from lease snapshots taken at `beginAuth` and
  /// `finish` of a PIN prompt.
  public static func bind(
    atBegin: WebEidFreshPinLeaseStore.ActiveLeaseSnapshot,
    atFinish: WebEidFreshPinLeaseStore.ActiveLeaseSnapshot
  ) -> Self {
    guard !atBegin.hasIncompleteInspection, !atFinish.hasIncompleteInspection else {
      return .ambiguous
    }
    let beginIDs = atBegin.activeLeaseIDs
    let finishIDs = atFinish.activeLeaseIDs
    if beginIDs.isEmpty, finishIDs.isEmpty {
      return .unleased
    }
    if beginIDs.count == 1,
      beginIDs == finishIDs,
      let leaseID = finishIDs.first,
      let expiresAt = atFinish.activeLeaseExpiries[leaseID]
    {
      return .lease(leaseID: leaseID, expiresAt: expiresAt)
    }
    return .ambiguous
  }
}
