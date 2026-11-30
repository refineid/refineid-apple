// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Lease-bound single-use candidate isolation, automatic expiry cleanup, and
/// non-reader acceptance conveniences for ``Pin1Memory``.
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

    /// Optional originating contactless lifecycle epoch preventing late NFC
    /// callbacks from restaging or claiming across a reader insertion.
    public let contactlessEpoch: LifecycleEpoch?

    /// Creates a leased-candidate staging target.
    public init(
      serial: ChipSerial,
      operationID: UUID,
      leaseID: UUID,
      expiresAt: Date,
      contactlessEpoch: LifecycleEpoch? = nil
    ) {
      self.serial = serial
      self.operationID = operationID
      self.leaseID = leaseID
      self.expiresAt = expiresAt
      self.contactlessEpoch = contactlessEpoch
    }
  }

  private static let minimumTimerDelaySeconds: TimeInterval = 0.005

  /// Stages a single-use leased PIN candidate with clamped TTL and optional
  /// contactless epoch validation, arming automatic expiry-driven zeroization.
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
    let maxExpiry = now.addingTimeInterval(
      WebEidValues.maximumBridgeTimeoutSeconds + WebEidValues.responseDeliveryGraceSeconds
    )
    let clampedExpiry = min(target.expiresAt, maxExpiry)
    return storage.withLock { current in
      if let epoch = target.contactlessEpoch {
        guard
          current.activeReaderEpochs[target.serial] == nil,
          (current.cardEpochs[target.serial] ?? 0) == epoch.value
        else {
          return false
        }
      }
      current.leasedCandidates[target.leaseID] = LeasedEntry(
        serial: target.serial,
        operationID: target.operationID,
        digits: store,
        expiresAt: clampedExpiry,
        contactlessEpoch: target.contactlessEpoch?.value
      )
      self.rescheduleExpiryTimerLocked(&current, now: now)
      return true
    }
  }

  /// Whether `serial` holds an unexpired staged leased candidate for `leaseID`.
  public func holdsLeasedCandidate(
    serial: ChipSerial,
    leaseID: UUID,
    forContactlessEpoch epoch: LifecycleEpoch? = nil,
    now: Date = Date()
  ) -> Bool {
    storage.withLock { current in
      guard let entry = current.leasedCandidates[leaseID], entry.serial == serial else {
        return false
      }
      if let expectedEpoch = epoch {
        guard
          current.activeReaderEpochs[serial] == nil,
          (current.cardEpochs[serial] ?? 0) == expectedEpoch.value
        else {
          return false
        }
        if let entryEpoch = entry.contactlessEpoch, entryEpoch != expectedEpoch.value {
          return false
        }
      } else if let entryEpoch = entry.contactlessEpoch {
        guard
          current.activeReaderEpochs[serial] == nil,
          (current.cardEpochs[serial] ?? 0) == entryEpoch
        else {
          return false
        }
      }
      return entry.expiresAt > now
    }
  }

  /// Atomically claims and removes the single-use candidate bound to `leaseID`
  /// without disturbing any accepted mTLS PIN or unleased candidate for the card.
  public func takeLeasedCandidate(
    serial: ChipSerial,
    leaseID: UUID,
    forContactlessEpoch epoch: LifecycleEpoch? = nil,
    now: Date = Date()
  ) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      guard
        let entry = current.leasedCandidates[leaseID],
        entry.serial == serial
      else {
        return nil
      }
      if let expectedEpoch = epoch {
        guard
          current.activeReaderEpochs[serial] == nil,
          (current.cardEpochs[serial] ?? 0) == expectedEpoch.value
        else {
          return nil
        }
        if let entryEpoch = entry.contactlessEpoch, entryEpoch != expectedEpoch.value {
          return nil
        }
      } else if let entryEpoch = entry.contactlessEpoch {
        guard
          current.activeReaderEpochs[serial] == nil,
          (current.cardEpochs[serial] ?? 0) == entryEpoch
        else {
          return nil
        }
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
  /// reschedules the background expiry timer whenever entries changed or
  /// remaining candidates have no armed timer.
  public func purgeExpiredLeasedCandidates(now: Date = Date()) {
    storage.withLock { current in
      self.purgeExpiredLeasedCandidatesLocked(&current, now: now, forceReschedule: false)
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
      self?.purgeExpiredFromTimer()
    }
    current.expiryTimer = timer
    timer.resume()
  }

  private func purgeExpiredFromTimer() {
    storage.withLock { current in
      self.purgeExpiredLeasedCandidatesLocked(&current, now: Date(), forceReschedule: true)
    }
  }

  private func purgeExpiredLeasedCandidatesLocked(
    _ current: inout Storage,
    now: Date,
    forceReschedule: Bool
  ) {
    let before = current.leasedCandidates.count
    current.leasedCandidates = current.leasedCandidates.filter { _, entry in
      entry.expiresAt > now
    }
    let changed = current.leasedCandidates.count != before
    if changed || (forceReschedule && !current.leasedCandidates.isEmpty) {
      rescheduleExpiryTimerLocked(&current, now: now)
    }
  }
}
