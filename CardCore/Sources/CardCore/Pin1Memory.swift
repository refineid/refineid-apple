// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import os

/// PIN 1 held for each card in the token extension, keyed by the full
/// ``ChipSerial``.
///
/// Unleased mTLS entries (`entries`) and Web eID leased NFC candidates
/// (`leasedCandidates`) occupy separate storage so a leased Web eID ceremony
/// never overwrites an accepted mTLS PIN for the same card, and unleased
/// callers never observe or consume leased candidates. A monotonic per-card
/// lifecycle epoch advances across every reader insertion, reader removal, and
/// contactless takeover so stale commits or delayed removal callbacks can never
/// cross transport boundaries.
public final class Pin1Memory: Sendable {
  // MARK: Nested Types

  /// The token that committed an accepted value; each token has its own.
  public struct Owner: Equatable, Sendable {
    private let identity = UUID()

    /// A new owner, distinct from every other.
    public init() {
      // The identity is the fresh UUID.
    }
  }

  /// Monotonic reader-insertion marker preventing delayed slot-removal
  /// callbacks or stale pre-removal commits from corrupting a reinserted card.
  public struct ReaderInsertion: Equatable, Sendable {
    internal let generation: UInt64
  }

  /// Monotonic per-card contactless epoch isolating NFC reads and commits from
  /// prior reader insertions and late removal callbacks.
  public struct LifecycleEpoch: Equatable, Sendable {
    internal let value: UInt64
  }

  /// Originating card, token owner, and transport lifecycle marker bound to an
  /// ``Acceptance`` so commits after card removal or transport changes fail closed.
  public struct AcceptanceTarget: Equatable, Sendable {
    /// Card chip serial the PIN belongs to.
    public let serial: ChipSerial

    /// Owning token instance.
    public let owner: Owner

    /// Originating physical reader insertion generation, or `nil` for contactless.
    public let readerInsertion: ReaderInsertion?

    /// Originating contactless lifecycle epoch, or `nil` to capture current epoch.
    public let contactlessEpoch: LifecycleEpoch?

    /// Creates an acceptance binding target.
    public init(
      serial: ChipSerial,
      owner: Owner,
      readerInsertion: ReaderInsertion? = nil,
      contactlessEpoch: LifecycleEpoch? = nil
    ) {
      self.serial = serial
      self.owner = owner
      self.readerInsertion = readerInsertion
      self.contactlessEpoch = contactlessEpoch
    }
  }

  /// A copy of a PIN taken before VERIFY consumes it, held as accepted only
  /// when committed within its originating per-card lifecycle epoch.
  public struct Acceptance: Sendable {
    fileprivate let serial: ChipSerial
    fileprivate let digits: ZeroizingDigitStore
    fileprivate let owner: Owner
    fileprivate let epoch: UInt64
    fileprivate let isReaderBound: Bool
  }

  internal enum State: Equatable {
    case candidate(operationID: UUID)
    case accepted(owner: Owner)
  }

  internal struct Entry {
    internal let digits: ZeroizingDigitStore
    internal let state: State

    internal var isCandidate: Bool {
      if case .candidate = state { return true }
      return false
    }

    internal var isAccepted: Bool {
      if case .accepted = state { return true }
      return false
    }
  }

  internal struct LeasedEntry {
    internal let serial: ChipSerial
    internal let operationID: UUID
    internal let digits: ZeroizingDigitStore
    internal let expiresAt: Date
  }

  /// `@unchecked Sendable` is sound because `Storage` is accessed exclusively
  /// inside `OSAllocatedUnfairLock`.
  internal struct Storage: @unchecked Sendable {
    internal var entries: [ChipSerial: Entry] = [:]
    internal var leasedCandidates: [UUID: LeasedEntry] = [:]
    internal var cardEpochs: [ChipSerial: UInt64] = [:]
    internal var activeReaderEpochs: [ChipSerial: UInt64] = [:]
    internal var expiryTimer: DispatchSourceTimer?
  }

  // MARK: Static Properties

  /// The token extension's PIN 1 memory.
  public static let shared = Pin1Memory()

  internal static let expiryQueue = DispatchQueue(
    label: "fi.refineid.pin1-memory.expiry",
    qos: .utility
  )

  // MARK: Properties

  internal let storage = OSAllocatedUnfairLock(initialState: Storage())

  // MARK: Lifecycle

  internal init() {
    // Starts empty: no PIN has been typed or accepted yet.
  }

  // MARK: Static Functions

  internal static func dropCandidates(
    in entries: inout [ChipSerial: Entry],
    except serial: ChipSerial
  ) {
    entries = entries.filter { key, entry in
      key == serial || !entry.isCandidate
    }
  }

  private static func isEpochCurrent(_ acceptance: Acceptance, in current: Storage) -> Bool {
    guard (current.cardEpochs[acceptance.serial] ?? 0) == acceptance.epoch else {
      return false
    }
    if acceptance.isReaderBound {
      return current.activeReaderEpochs[acceptance.serial] == acceptance.epoch
    }
    return current.activeReaderEpochs[acceptance.serial] == nil
  }

  // MARK: Functions

  /// Whether this card has an unleased candidate or an accepted value.
  public func holdsValue(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      Self.dropCandidates(in: &current.entries, except: serial)
      return current.entries[serial] != nil
    }
  }

  /// Stages a typed, unverified unleased PIN for this card, replacing its value.
  @discardableResult
  public func stageCandidate(
    digits: String,
    serial: ChipSerial,
    operationID: UUID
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
      current.entries[serial] = Entry(digits: store, state: .candidate(operationID: operationID))
    }
    return true
  }

  /// Drops any unleased or leased candidate the given sheet staged.
  public func cancelCandidate(operationID: UUID) {
    storage.withLock { current in
      current.entries = current.entries.filter { _, entry in
        if case .candidate(let storedOpID) = entry.state {
          return storedOpID != operationID
        }
        return true
      }
      current.leasedCandidates = current.leasedCandidates.filter { _, entry in
        entry.operationID != operationID
      }
      self.rescheduleExpiryTimerLocked(&current, now: Date())
    }
  }

  /// A copy of this card's unleased candidate, left in place until VERIFY decides it.
  public func checkoutCandidate(serial: ChipSerial) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      Self.dropCandidates(in: &current.entries, except: serial)
      guard let entry = current.entries[serial], entry.isCandidate else { return nil }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    return copy.map(Pin1.init(owning:))
  }

  /// Drops this card's unleased value when it is a candidate.
  public func clearCandidate(serial: ChipSerial) {
    storage.withLock { current in
      if current.entries[serial]?.isCandidate == true {
        current.entries[serial] = nil
      }
    }
  }

  /// Drops this card's value when it is accepted, keeping a staged candidate.
  public func clearAccepted(serial: ChipSerial) {
    storage.withLock { current in
      if current.entries[serial]?.isAccepted == true {
        current.entries[serial] = nil
      }
    }
  }

  /// A copy of the PIN this card accepted, or nil when none is held.
  public func checkoutAccepted(serial: ChipSerial) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      guard let entry = current.entries[serial], entry.isAccepted else { return nil }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    return copy.map(Pin1.init(owning:))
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

  /// Copies `pin` for acceptance bound explicitly to `target`.
  public func acceptance(
    of pin: borrowing Pin1,
    boundTo target: AcceptanceTarget,
    after probe: RetryProbeOutcome,
    pristineAllowance: UInt8 = RetryCount.pristineAllowance
  ) -> Acceptance? {
    guard Pin1Retention.permitsHolding(after: probe, allowance: pristineAllowance) else {
      return nil
    }
    return acceptance(of: pin, boundTo: target)
  }

  /// Copies `pin` for acceptance bound explicitly to `target` before a
  /// PIN-opened channel consumes it.
  public func acceptance(
    of pin: borrowing Pin1,
    boundTo target: AcceptanceTarget
  ) -> Acceptance {
    let epoch: UInt64
    let isReaderBound: Bool
    if let insertion = target.readerInsertion {
      epoch = insertion.generation
      isReaderBound = true
    } else if let contactlessEpoch = target.contactlessEpoch {
      epoch = contactlessEpoch.value
      isReaderBound = false
    } else {
      epoch = storage.withLock { current in current.cardEpochs[target.serial] ?? 0 }
      isReaderBound = false
    }
    return Acceptance(
      serial: target.serial,
      digits: pin.cachedCopy(),
      owner: target.owner,
      epoch: epoch,
      isReaderBound: isReaderBound
    )
  }

  /// Validates the originating per-card epoch under lock before committing the
  /// accepted PIN or dropping an unleased candidate on retention denial.
  public func commit(
    _ acceptance: Acceptance,
    after probe: RetryProbeOutcome,
    pristineAllowance: UInt8 = RetryCount.pristineAllowance
  ) {
    let permitted = Pin1Retention.permitsHolding(after: probe, allowance: pristineAllowance)
    storage.withLock { current in
      guard Self.isEpochCurrent(acceptance, in: current) else { return }
      if permitted {
        current.entries[acceptance.serial] = Entry(
          digits: acceptance.digits, state: .accepted(owner: acceptance.owner))
      } else if current.entries[acceptance.serial]?.isCandidate == true {
        current.entries[acceptance.serial] = nil
      }
    }
  }

  /// Holds the value as accepted once verified, rejecting stale acceptances
  /// whose originating per-card lifecycle epoch no longer matches.
  public func commit(_ acceptance: Acceptance) {
    storage.withLock { current in
      guard Self.isEpochCurrent(acceptance, in: current) else { return }
      current.entries[acceptance.serial] = Entry(
        digits: acceptance.digits, state: .accepted(owner: acceptance.owner))
    }
  }

  deinit {
    let timer = storage.withLock { current -> DispatchSourceTimer? in
      let existing = current.expiryTimer
      current.expiryTimer = nil
      return existing
    }
    timer?.cancel()
  }
}
