// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Lease-bound single-use candidate isolation and reader-insertion generation
/// tracking for ``Pin1Memory``.
extension Pin1Memory {
  /// Records a fresh physical reader insertion for `serial`, clears any prior
  /// accepted or staged PIN 1 for that card, advances its monotonic generation
  /// counter, and marks that generation active.
  public func recordReaderInsertion(serial: ChipSerial) -> ReaderInsertion {
    storage.withLock { current in
      current.entries[serial] = nil
      current.leasedCandidates = current.leasedCandidates.filter { _, entry in
        entry.serial != serial
      }
      let next = (current.nextReaderGeneration[serial] ?? 0) &+ 1
      current.nextReaderGeneration[serial] = next
      current.activeReaderGenerations[serial] = next
      return ReaderInsertion(generation: next)
    }
  }

  /// Drops this card's values and clears its active reader insertion only when
  /// `insertion` is still the live reader insertion for `serial`.
  ///
  /// Clearing `activeReaderGenerations[serial]` to `nil` while preserving the
  /// monotonic `nextReaderGeneration` counter rejects delayed removal callbacks
  /// and late reader commits bound to `insertion`, while allowing subsequent
  /// contactless NFC sessions (`readerGeneration == nil`) to commit normally.
  public func clear(serial: ChipSerial, forReaderInsertion insertion: ReaderInsertion) {
    storage.withLock { current in
      guard current.activeReaderGenerations[serial] == insertion.generation else { return }
      current.entries[serial] = nil
      current.leasedCandidates = current.leasedCandidates.filter { _, entry in
        entry.serial != serial
      }
      current.activeReaderGenerations[serial] = nil
    }
  }

  /// Whether this card currently holds a card-verified accepted PIN 1.
  public func holdsAccepted(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      current.entries[serial]?.isAccepted == true
    }
  }

  /// Whether `serial` holds a staged unleased candidate (pure query, no mutation).
  public func holdsUnleasedCandidate(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      current.entries[serial]?.isCandidate == true
    }
  }

  /// Stages a single-use leased PIN candidate with its lease expiry in storage
  /// separate from mTLS `accepted` entries so a Web eID ceremony never evicts
  /// an accepted mTLS PIN.
  @discardableResult
  public func stageLeasedCandidate(
    digits: String,
    serial: ChipSerial,
    operationID: UUID,
    leaseID: UUID,
    expiresAt: Date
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
    storage.withLock { current in
      current.leasedCandidates[leaseID] = LeasedEntry(
        serial: serial,
        operationID: operationID,
        digits: store,
        expiresAt: expiresAt
      )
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
  /// without disturbing any accepted mTLS PIN stored for the same card.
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
      guard entry.expiresAt > now else { return nil }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    guard let copy else { return nil }
    return Pin1(owning: copy)
  }

  /// Drops only leased candidates whose own lease expiry has passed, never
  /// evicting newly staged live candidates from another concurrent session.
  public func purgeExpiredLeasedCandidates(now: Date = Date()) {
    storage.withLock { current in
      current.leasedCandidates = current.leasedCandidates.filter { _, entry in
        entry.expiresAt > now
      }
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
      boundTo: AcceptanceTarget(serial: serial, owner: owner, readerInsertion: nil),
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
      boundTo: AcceptanceTarget(serial: serial, owner: owner, readerInsertion: nil),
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
    acceptance(
      of: pin,
      boundTo: AcceptanceTarget(serial: serial, owner: owner, readerInsertion: nil)
    )
  }
}
