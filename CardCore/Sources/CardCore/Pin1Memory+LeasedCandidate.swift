// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Lease-bound single-use candidate isolation and reader-insertion generation
/// tracking for ``Pin1Memory``.
extension Pin1Memory {
  /// Records a fresh physical reader insertion for `serial`, clears any prior
  /// accepted or staged PIN 1 for that card, advances its generation token,
  /// and returns that generation.
  public func recordReaderInsertion(serial: ChipSerial) -> ReaderInsertion {
    storage.withLock { current in
      current.entries[serial] = nil
      let next = (current.readerGenerations[serial] ?? 0) &+ 1
      current.readerGenerations[serial] = next
      return ReaderInsertion(generation: next)
    }
  }

  /// Drops this card's value and invalidates its generation only when
  /// `insertion` is still the latest physical reader insertion for `serial`,
  /// rejecting both delayed callbacks from prior insertions and late commits
  /// prepared before removal.
  public func clear(serial: ChipSerial, forReaderInsertion insertion: ReaderInsertion) {
    storage.withLock { current in
      guard current.readerGenerations[serial] == insertion.generation else { return }
      current.entries[serial] = nil
      current.readerGenerations[serial] = insertion.generation &+ 1
    }
  }

  /// Whether this card currently holds a card-verified accepted PIN 1.
  public func holdsAccepted(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      current.entries[serial]?.isAccepted == true
    }
  }

  /// Stages a typed, unverified PIN for `serial`, optionally bound exclusively
  /// to one Web eID ceremony `leaseID`.
  @discardableResult
  public func stageCandidate(
    digits: String,
    serial: ChipSerial,
    operationID: UUID,
    leaseID: UUID?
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
      Self.dropCandidates(in: &current.entries, except: serial)
      current.entries[serial] = Entry(
        digits: store,
        state: .candidate(operationID: operationID, leaseID: leaseID)
      )
    }
    return true
  }

  /// Whether `serial` holds a staged candidate matching `leaseID` exactly.
  public func holdsCandidate(serial: ChipSerial, leaseID: UUID?) -> Bool {
    storage.withLock { current in
      Self.dropCandidates(in: &current.entries, except: serial)
      guard
        let entry = current.entries[serial],
        case .candidate(_, let storedLeaseID) = entry.state
      else {
        return false
      }
      return storedLeaseID == leaseID
    }
  }

  /// Atomically claims and removes a single-use candidate bound to `leaseID`
  /// so no other operation on the same card can observe or reuse it.
  public func takeCandidate(serial: ChipSerial, leaseID: UUID) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      guard
        let entry = current.entries[serial],
        case .candidate(_, let storedLeaseID) = entry.state,
        storedLeaseID == leaseID
      else {
        return nil
      }
      current.entries[serial] = nil
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    guard let copy else { return nil }
    return Pin1(owning: copy)
  }

  /// Drops any leased candidates whose lease no longer matches `activeLeaseID`.
  public func purgeCandidates(notMatchingLeaseID activeLeaseID: UUID?) {
    storage.withLock { current in
      current.entries = current.entries.filter { _, entry in
        guard case .candidate(_, let storedLeaseID) = entry.state else {
          return true
        }
        guard let storedLeaseID else { return true }
        return storedLeaseID == activeLeaseID
      }
    }
  }
}
