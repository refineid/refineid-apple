// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Transport-epoch lifecycle transitions, epoch-scoped checkouts, and explicit
/// clear-generation invalidation for ``Pin1Memory``.
extension Pin1Memory {
  internal static func removeLeasedLocked(
    for serial: ChipSerial,
    in current: inout Storage
  ) -> Bool {
    let before = current.leasedCandidates.count
    current.leasedCandidates = current.leasedCandidates.filter { _, entry in
      entry.serial != serial
    }
    return current.leasedCandidates.count != before
  }

  /// Records a fresh physical reader insertion for `serial`, clears any prior
  /// accepted or staged PIN 1, advances its monotonic epoch, and marks that
  /// epoch reader-owned.
  public func recordReaderInsertion(serial: ChipSerial) -> ReaderInsertion {
    storage.withLock { current in
      current.entries[serial] = nil
      let removedLeased = Self.removeLeasedLocked(for: serial, in: &current)
      let next = (current.cardEpochs[serial] ?? 0) &+ 1
      current.cardEpochs[serial] = next
      current.activeReaderEpochs[serial] = next
      if removedLeased {
        self.rescheduleExpiryTimerLocked(&current, now: Date())
      }
      return ReaderInsertion(generation: next)
    }
  }

  /// Drops this card's values, clears reader ownership, and advances the
  /// per-card epoch when `insertion` is still the live reader insertion.
  public func clear(serial: ChipSerial, forReaderInsertion insertion: ReaderInsertion) {
    storage.withLock { current in
      guard current.activeReaderEpochs[serial] == insertion.generation else { return }
      current.entries[serial] = nil
      let removedLeased = Self.removeLeasedLocked(for: serial, in: &current)
      current.activeReaderEpochs[serial] = nil
      current.cardEpochs[serial] = (current.cardEpochs[serial] ?? 0) &+ 1
      if removedLeased {
        self.rescheduleExpiryTimerLocked(&current, now: Date())
      }
    }
  }

  /// Acquires a contactless lifecycle epoch for `serial`.
  public func recordContactlessAcquisition(serial: ChipSerial) -> LifecycleEpoch {
    storage.withLock { current in
      if current.activeReaderEpochs[serial] != nil {
        current.entries[serial] = nil
        let removedLeased = Self.removeLeasedLocked(for: serial, in: &current)
        current.activeReaderEpochs[serial] = nil
        let next = (current.cardEpochs[serial] ?? 0) &+ 1
        current.cardEpochs[serial] = next
        if removedLeased {
          self.rescheduleExpiryTimerLocked(&current, now: Date())
        }
        return LifecycleEpoch(value: next)
      }
      return LifecycleEpoch(value: current.cardEpochs[serial] ?? 0)
    }
  }

  /// Stages an unleased candidate ONLY when `epoch` is still the live
  /// contactless epoch for `serial`.
  @discardableResult
  public func stageCandidate(
    digits: String,
    serial: ChipSerial,
    operationID: UUID,
    forContactlessEpoch epoch: LifecycleEpoch
  ) -> Bool {
    guard
      let store = CredentialDigits.validated(
        digits,
        minimumCount: Pin1.minimumDigitCount,
        maximumCount: Pin1.maximumDigitCount
      )
    else {
      return false
    }
    return storage.withLock { current in
      guard
        current.activeReaderEpochs[serial] == nil,
        (current.cardEpochs[serial] ?? 0) == epoch.value
      else {
        return false
      }
      Self.dropCandidates(in: &current.entries, except: serial)
      current.entries[serial] = Entry(digits: store, state: .candidate(operationID: operationID))
      return true
    }
  }

  /// Checks out an unleased candidate ONLY when `epoch` is still current.
  public func checkoutCandidate(
    serial: ChipSerial,
    forContactlessEpoch epoch: LifecycleEpoch
  ) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      guard
        current.activeReaderEpochs[serial] == nil,
        (current.cardEpochs[serial] ?? 0) == epoch.value
      else {
        return nil
      }
      Self.dropCandidates(in: &current.entries, except: serial)
      guard let entry = current.entries[serial], entry.isCandidate else { return nil }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    return copy.map(Pin1.init(owning:))
  }

  /// Checks out an accepted PIN 1 ONLY when `insertion` is still active.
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

  /// Checks out an accepted PIN 1 ONLY when `serial` is contactless in `epoch`.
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

  /// Whether this card holds a card-verified accepted PIN 1 (diagnostics/tests).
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

  /// Whether `serial` holds a staged unleased candidate (pure query).
  public func holdsUnleasedCandidate(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      current.entries[serial]?.isCandidate == true
    }
  }

  /// Whether `serial` holds a staged unleased candidate valid for contactless `epoch`.
  public func holdsUnleasedCandidate(
    serial: ChipSerial,
    forContactlessEpoch epoch: LifecycleEpoch
  ) -> Bool {
    storage.withLock { current in
      current.activeReaderEpochs[serial] == nil
        && (current.cardEpochs[serial] ?? 0) == epoch.value
        && current.entries[serial]?.isCandidate == true
    }
  }

  /// Drops this card's value when it is accepted, keeping a staged candidate,
  /// and advances the card's clear generation so in-flight acceptances fail closed.
  public func clearAccepted(serial: ChipSerial) {
    storage.withLock { current in
      current.clearGenerations[serial] = (current.clearGenerations[serial] ?? 0) &+ 1
      if current.entries[serial]?.isAccepted == true {
        current.entries[serial] = nil
      }
    }
  }

  /// Applies ``Pin1Retention`` to the probe that precedes a PIN-bearing command.
  @discardableResult
  public func retain(
    after probe: RetryProbeOutcome,
    serial: ChipSerial,
    pristineAllowance: UInt8 = RetryCount.pristineAllowance
  ) -> Bool {
    guard Pin1Retention.permitsHolding(after: probe, allowance: pristineAllowance) else {
      clearAccepted(serial: serial)
      return false
    }
    return true
  }

  /// Drops this card's unleased value when it is a candidate.
  public func clearCandidate(serial: ChipSerial) {
    storage.withLock { current in
      if current.entries[serial]?.isCandidate == true {
        current.entries[serial] = nil
      }
    }
  }

  /// Drops this card's unleased value and any leased candidates for it, advancing
  /// its clear generation so any in-flight `Acceptance` prepared earlier fails closed.
  public func clear(serial: ChipSerial) {
    storage.withLock { current in
      current.entries[serial] = nil
      current.clearGenerations[serial] = (current.clearGenerations[serial] ?? 0) &+ 1
      let removedLeased = Self.removeLeasedLocked(for: serial, in: &current)
      if removedLeased {
        self.rescheduleExpiryTimerLocked(&current, now: Date())
      }
    }
  }

  /// Drops this card's accepted value when `owner` committed it, advancing
  /// its clear generation so any in-flight acceptance fails closed.
  public func clear(serial: ChipSerial, ownedBy owner: Owner) {
    storage.withLock { current in
      current.clearGenerations[serial] = (current.clearGenerations[serial] ?? 0) &+ 1
      if current.entries[serial]?.state == .accepted(owner: owner) {
        current.entries[serial] = nil
      }
    }
  }

  /// Drops every unleased and leased value, advancing the global clear generation
  /// so any in-flight `Acceptance` prepared earlier fails closed.
  public func clearAll() {
    storage.withLock { current in
      current.entries.removeAll()
      current.globalClearGeneration &+= 1
      let hadLeased = !current.leasedCandidates.isEmpty
      current.leasedCandidates.removeAll()
      if hadLeased {
        self.rescheduleExpiryTimerLocked(&current, now: Date())
      }
    }
  }
}
