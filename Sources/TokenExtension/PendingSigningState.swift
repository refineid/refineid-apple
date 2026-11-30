// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation

/// Remembers per-card, per-operation signing intent across NFC field renewals.
///
/// Keyed by `(ChipSerial, leaseID?)` so a pending retap for one card or Web eID
/// ceremony cannot overwrite or be cleared by another card or concurrent request.
internal final class PendingSigningState: @unchecked Sendable {
  private struct PendingKey: Hashable {
    let serial: ChipSerial
    let leaseID: UUID?
  }

  internal static let shared = PendingSigningState()
  private static let validDurationSeconds: Int = 25
  private static let validDuration: Duration = .seconds(validDurationSeconds)

  private let lock = NSLock()
  private var entries: [PendingKey: ContinuousClock.Instant] = [:]

  private init() {
    // Singleton instance.
  }

  /// Records that a signature for `(serial, leaseID)` awaits the next NFC field.
  internal func recordPendingSign(serial: ChipSerial, leaseID: UUID?) {
    lock.lock()
    defer { lock.unlock() }
    let now = ContinuousClock.now
    pruneExpiredLocked(now: now)
    entries[PendingKey(serial: serial, leaseID: leaseID)] = now
    TokenLog.trace("field recovery: pending intent recorded leased=\(leaseID != nil)")
  }

  /// Whether a live pending sign exists for the exact `(serial, leaseID)` pair.
  internal func isPendingSign(serial: ChipSerial, leaseID: UUID?) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    pruneExpiredLocked(now: ContinuousClock.now)
    return entries[PendingKey(serial: serial, leaseID: leaseID)] != nil
  }

  /// Whether `serial` has either a live unleased pending sign (only when
  /// `allowUnleased` is true) or a live pending sign matching `activeLeaseIDs`.
  internal func hasPendingSign(
    for serial: ChipSerial,
    activeLeaseIDs: Set<UUID>,
    allowUnleased: Bool
  ) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    pruneExpiredLocked(now: ContinuousClock.now)
    if allowUnleased, entries[PendingKey(serial: serial, leaseID: nil)] != nil {
      return true
    }
    return entries.keys.contains { key in
      guard key.serial == serial, let leaseID = key.leaseID else { return false }
      return activeLeaseIDs.contains(leaseID)
    }
  }

  /// Returns the single live leased pending sign for `serial` whose `leaseID` is
  /// still active on disk, or `nil` when none (or multiple ambiguous) exist.
  internal func pendingLeaseID(
    for serial: ChipSerial,
    matching activeLeaseIDs: Set<UUID>
  ) -> UUID? {
    lock.lock()
    defer { lock.unlock() }
    pruneExpiredLocked(now: ContinuousClock.now)
    let matches = entries.keys.compactMap { key -> UUID? in
      guard key.serial == serial, let leaseID = key.leaseID, activeLeaseIDs.contains(leaseID)
      else {
        return nil
      }
      return leaseID
    }
    return matches.count == 1 ? matches.first : nil
  }

  /// Clears only the matching `(serial, leaseID)` pending intent.
  internal func clear(serial: ChipSerial, leaseID: UUID?) {
    lock.lock()
    defer { lock.unlock() }
    entries.removeValue(forKey: PendingKey(serial: serial, leaseID: leaseID))
    TokenLog.trace("field recovery: pending intent cleared leased=\(leaseID != nil)")
  }

  /// Clears pending intents for any revoked, consumed, or expired leases of `serial`.
  internal func clear(serial: ChipSerial, leaseIDs: Set<UUID>) {
    guard !leaseIDs.isEmpty else { return }
    lock.lock()
    defer { lock.unlock() }
    for leaseID in leaseIDs {
      entries.removeValue(forKey: PendingKey(serial: serial, leaseID: leaseID))
    }
  }

  private func pruneExpiredLocked(now: ContinuousClock.Instant) {
    entries = entries.filter { _, timestamp in
      now - timestamp < Self.validDuration
    }
  }
}
