// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Lease-bound single-use candidate isolation, automatic expiry cleanup, and
/// monotonic per-card transport lifecycle tracking for ``Pin1Memory``.
extension Pin1Memory {
  /// Ceremony metadata scoping one single-use leased NFC PIN candidate.
  public struct LeasedTarget: Equatable, Sendable {
    /// Card chip serial the candidate belongs to.
    public let serial: ChipSerial

    /// PIN prompt operation identifier for cancellation correlation.
    public let operationID: UUID

    /// Web eID lease identifier binding the candidate to one ceremony.
    public let leaseID: UUID

    /// Wall-clock lease expiry after which the candidate is zeroized automatically.
    public let expiresAt: Date

    /// Creates a leased-candidate staging target.
    public init(serial: ChipSerial, operationID: UUID, leaseID: UUID, expiresAt: Date) {
      self.serial = serial
      self.operationID = operationID
      self.leaseID = leaseID
      self.expiresAt = expiresAt
    }
  }

  private static let minimumTimerDelaySeconds: TimeInterval = 0.005

  /// Records a fresh physical reader insertion for `serial`, clears any prior
  /// accepted or staged PIN 1, advances its monotonic epoch, and marks that
  /// epoch reader-owned.
  public func recordReaderInsertion(serial: ChipSerial) -> ReaderInsertion {
    storage.withLock { current in
      current.entries[serial] = nil
      current.leasedCandidates = current.leasedCandidates.filter { _, entry in
        entry.serial != serial
      }
      let next = (current.cardEpochs[serial] ?? 0) &+ 1
      current.cardEpochs[serial] = next
      current.activeReaderEpochs[serial] = next
      self.rescheduleExpiryTimerLocked(&current, now: Date())
      return ReaderInsertion(generation: next)
    }
  }

  /// Drops this card's values, clears reader ownership, and advances the
  /// per-card epoch when `insertion` is still the live reader insertion.
  ///
  /// Advancing `cardEpochs[serial]` on removal rejects both late reader commits
  /// and pre-reader NFC acceptances prepared before insertion, while fresh
  /// post-removal contactless acquisitions receive the new epoch.
  public func clear(serial: ChipSerial, forReaderInsertion insertion: ReaderInsertion) {
    storage.withLock { current in
      guard current.activeReaderEpochs[serial] == insertion.generation else { return }
      current.entries[serial] = nil
      current.leasedCandidates = current.leasedCandidates.filter { _, entry in
        entry.serial != serial
      }
      current.activeReaderEpochs[serial] = nil
      current.cardEpochs[serial] = (current.cardEpochs[serial] ?? 0) &+ 1
      self.rescheduleExpiryTimerLocked(&current, now: Date())
    }
  }

  /// Acquires a contactless lifecycle epoch for `serial`.
  ///
  /// If a reader insertion is still marked active (e.g. card moved to NFC
  /// before the reader's KVO removal callback fired), clears the reader-owned
  /// PIN immediately, drops reader ownership, and advances the epoch. Otherwise
  /// preserves existing contactless entries across NFC retaps.
  public func recordContactlessAcquisition(serial: ChipSerial) -> LifecycleEpoch {
    storage.withLock { current in
      if current.activeReaderEpochs[serial] != nil {
        current.entries[serial] = nil
        current.leasedCandidates = current.leasedCandidates.filter { _, entry in
          entry.serial != serial
        }
        current.activeReaderEpochs[serial] = nil
        let next = (current.cardEpochs[serial] ?? 0) &+ 1
        current.cardEpochs[serial] = next
        self.rescheduleExpiryTimerLocked(&current, now: Date())
        return LifecycleEpoch(value: next)
      }
      return LifecycleEpoch(value: current.cardEpochs[serial] ?? 0)
    }
  }

  /// Checks out an accepted PIN 1 ONLY when `insertion` is still the active
  /// reader epoch for `serial`.
  public func checkoutAccepted(
    serial: ChipSerial,
    forReaderInsertion insertion: ReaderInsertion
  ) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      guard
        current.activeReaderEpochs[serial] == insertion.generation,
        (current.cardEpochs[serial] ?? 0) == insertion.generation,
        let entry = current.entries[serial],
        entry.isAccepted
      else {
        return nil
      }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    return copy.map(Pin1.init(owning:))
  }

  /// Checks out an accepted PIN 1 ONLY when `serial` is contactless (no active
  /// reader ownership) and still in `epoch`.
  public func checkoutAccepted(
    serial: ChipSerial,
    forContactlessEpoch epoch: LifecycleEpoch
  ) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      guard
        current.activeReaderEpochs[serial] == nil,
        (current.cardEpochs[serial] ?? 0) == epoch.value,
        let entry = current.entries[serial],
        entry.isAccepted
      else {
        return nil
      }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    return copy.map(Pin1.init(owning:))
  }

  /// Whether this card currently holds a card-verified accepted PIN 1.
  public func holdsAccepted(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      current.entries[serial]?.isAccepted == true
    }
  }

  /// Whether `serial` holds an accepted PIN 1 valid for contactless `epoch`.
  public func holdsAccepted(serial: ChipSerial, forContactlessEpoch epoch: LifecycleEpoch) -> Bool {
    storage.withLock { current in
      current.activeReaderEpochs[serial] == nil
        && (current.cardEpochs[serial] ?? 0) == epoch.value
        && current.entries[serial]?.isAccepted == true
    }
  }

  /// Whether `serial` holds a staged unleased candidate (pure query, no mutation).
  public func holdsUnleasedCandidate(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      current.entries[serial]?.isCandidate == true
    }
  }

  /// Stages a single-use leased PIN candidate in storage separate from mTLS
  /// `accepted` entries and arms automatic expiry-driven zeroization.
  @discardableResult
  public func stageLeasedCandidate(
    digits: String,
    for target: LeasedTarget,
    now: Date = Date()
  ) -> Bool {
    guard
      target.expiresAt > now,
      let store = CredentialDigits.validated(
        digits,
        minimumCount: Pin1.minimumDigitCount,
        maximumCount: Pin1.maximumDigitCount
      )
    else {
      return false
    }
    storage.withLock { current in
      current.leasedCandidates[target.leaseID] = LeasedEntry(
        serial: target.serial,
        operationID: target.operationID,
        digits: store,
        expiresAt: target.expiresAt
      )
      self.rescheduleExpiryTimerLocked(&current, now: now)
    }
    return true
  }

  /// Whether `serial` holds an unexpired staged leased candidate for `leaseID`.
  public func holdsLeasedCandidate(
    serial: ChipSerial,
    leaseID: UUID,
    now: Date = Date()
  ) -> Bool {
    storage.withLock { current in
      guard let entry = current.leasedCandidates[leaseID] else { return false }
      return entry.serial == serial && entry.expiresAt > now
    }
  }

  /// Atomically claims and removes the single-use candidate bound to `leaseID`
  /// without disturbing any accepted mTLS PIN or unleased candidate for the card.
  public func takeLeasedCandidate(
    serial: ChipSerial,
    leaseID: UUID,
    now: Date = Date()
  ) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      guard
        let entry = current.leasedCandidates[leaseID],
        entry.serial == serial
      else {
        return nil
      }
      current.leasedCandidates[leaseID] = nil
      self.rescheduleExpiryTimerLocked(&current, now: now)
      guard entry.expiresAt > now else { return nil }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    return copy.map(Pin1.init(owning:))
  }

  /// Immediately drops staged leased candidates for revoked or terminated leases.
  public func removeLeasedCandidates(leaseIDs: Set<UUID>) {
    guard !leaseIDs.isEmpty else { return }
    storage.withLock { current in
      var changed = false
      for leaseID in leaseIDs where current.leasedCandidates.removeValue(forKey: leaseID) != nil {
        changed = true
      }
      if changed {
        self.rescheduleExpiryTimerLocked(&current, now: Date())
      }
    }
  }

  /// Drops only leased candidates whose own lease expiry has passed and
  /// reschedules the background expiry timer for any remaining live entries.
  public func purgeExpiredLeasedCandidates(now: Date = Date()) {
    storage.withLock { current in
      current.leasedCandidates = current.leasedCandidates.filter { _, entry in
        entry.expiresAt > now
      }
      self.rescheduleExpiryTimerLocked(&current, now: now)
    }
  }

  /// Copies `pin` for acceptance by `owner` after VERIFY (non-reader convenience).
  public func acceptance(
    of pin: borrowing Pin1,
    serial: ChipSerial,
    after probe: RetryProbeOutcome,
    owner: Owner
  ) -> Acceptance? {
    acceptance(
      of: pin,
      boundTo: AcceptanceTarget(serial: serial, owner: owner),
      after: probe,
      pristineAllowance: RetryCount.pristineAllowance
    )
  }

  /// Copies `pin` for acceptance by `owner` after VERIFY under `pristineAllowance`.
  public func acceptance(
    of pin: borrowing Pin1,
    serial: ChipSerial,
    after probe: RetryProbeOutcome,
    pristineAllowance: UInt8,
    owner: Owner
  ) -> Acceptance? {
    acceptance(
      of: pin,
      boundTo: AcceptanceTarget(serial: serial, owner: owner),
      after: probe,
      pristineAllowance: pristineAllowance
    )
  }

  /// Copies `pin` for acceptance by `owner` before a PIN-opened channel consumes it.
  public func acceptance(
    of pin: borrowing Pin1,
    serial: ChipSerial,
    owner: Owner
  ) -> Acceptance {
    acceptance(of: pin, boundTo: AcceptanceTarget(serial: serial, owner: owner))
  }

  /// Drops this card's unleased value and any leased candidates for it.
  public func clear(serial: ChipSerial) {
    storage.withLock { current in
      current.entries[serial] = nil
      current.leasedCandidates = current.leasedCandidates.filter { _, entry in
        entry.serial != serial
      }
      self.rescheduleExpiryTimerLocked(&current, now: Date())
    }
  }

  /// Drops this card's accepted value when `owner` committed it.
  public func clear(serial: ChipSerial, ownedBy owner: Owner) {
    storage.withLock { current in
      if current.entries[serial]?.state == .accepted(owner: owner) {
        current.entries[serial] = nil
      }
    }
  }

  /// Drops every unleased and leased value.
  public func clearAll() {
    storage.withLock { current in
      current.entries.removeAll()
      current.leasedCandidates.removeAll()
      self.rescheduleExpiryTimerLocked(&current, now: Date())
    }
  }

  internal func rescheduleExpiryTimerLocked(_ current: inout Storage, now: Date) {
    current.expiryTimer?.cancel()
    current.expiryTimer = nil
    guard let earliest = current.leasedCandidates.values.map(\.expiresAt).min() else {
      return
    }
    let delay = max(Self.minimumTimerDelaySeconds, earliest.timeIntervalSince(now))
    let timer = DispatchSource.makeTimerSource(queue: Self.expiryQueue)
    timer.schedule(deadline: .now() + delay)
    timer.setEventHandler { [weak self] in
      self?.purgeExpiredLeasedCandidates()
    }
    current.expiryTimer = timer
    timer.resume()
  }
}
