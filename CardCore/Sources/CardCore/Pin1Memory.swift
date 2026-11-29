// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import os

/// PIN 1 held for each card in the token extension, keyed by the full
/// ``ChipSerial``.
///
/// Each card has at most one value, in one of two states. A candidate is a
/// PIN the holder typed in the system sheet that the card has not verified
/// yet: CryptoTokenKit collects it before the field opens, and it is kept
/// across field loss and token recreation until VERIFY is attempted, its
/// sheet is cancelled, or the card is forgotten. Only one candidate exists
/// at a time; staging or asking about one card drops a candidate held for
/// any other. An accepted value is a PIN the card verified, held for silent
/// reuse only while ``Pin1Retention`` permits it (RAPP v26.11.8 section 11
/// item 2, FINEID S1 v4.2 section 3.5).
///
/// Values live only in zeroizing process memory and are never persisted.
/// The CryptoTokenKit ``TokenInstanceID`` keys nothing here.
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

  /// Monotonic reader-insertion marker preventing a delayed slot-removal
  /// callback from clearing a fresh PIN entered after card reinsertion.
  public struct ReaderInsertion: Equatable, Sendable {
    internal let generation: UInt64
  }

  /// A copy of a PIN taken before VERIFY consumes it, held as accepted
  /// only when committed after the card verified it.
  public struct Acceptance: Sendable {
    fileprivate let serial: ChipSerial
    fileprivate let digits: ZeroizingDigitStore
    fileprivate let owner: Owner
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

  internal struct Storage {
    internal var entries: [ChipSerial: Entry] = [:]
    internal var readerGenerations: [ChipSerial: UInt64] = [:]
    internal var failClosed: Bool
    internal var freshPinFenceDeadline: ContinuousClock.Instant?

    internal var isAcceptedCachingSuppressed: Bool {
      failClosed || freshPinFenceDeadline != nil
    }
  }

  // MARK: Static Properties

  /// The token extension's PIN 1 memory.
  public static let shared = Pin1Memory(fence: FreshPinFence.platformDefault())

  // MARK: Properties

  internal let fence: FreshPinFence
  internal let storage: OSAllocatedUnfairLock<Storage>

  // MARK: Lifecycle

  internal init(fence: FreshPinFence) {
    self.fence = fence
    self.storage = OSAllocatedUnfairLock(
      initialState: Storage(failClosed: fence.initialFailClosed)
    )
  }

  internal convenience init() {
    self.init(fence: FreshPinFence.disabled())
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

  // MARK: Functions

  /// Whether this card has a candidate or an accepted value.
  public func holdsValue(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      Self.dropCandidates(in: &current.entries, except: serial)
      return current.entries[serial] != nil
    }
  }

  /// Stages a typed, unverified PIN for this card, replacing its value.
  ///
  /// Returns false and stages nothing when the digits are not a PIN 1.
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
      _ = syncFreshPinFenceLocked(&current)
      Self.dropCandidates(in: &current.entries, except: serial)
      current.entries[serial] = Entry(digits: store, state: .candidate(operationID: operationID))
    }
    return true
  }

  /// Drops the candidate the given sheet staged, if it is still held.
  public func cancelCandidate(operationID: UUID) {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      current.entries = current.entries.filter { _, entry in
        entry.state != .candidate(operationID: operationID)
      }
    }
  }

  /// A copy of this card's candidate, left in place until VERIFY decides it.
  public func checkoutCandidate(serial: ChipSerial) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      Self.dropCandidates(in: &current.entries, except: serial)
      guard let entry = current.entries[serial], entry.isCandidate else { return nil }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    guard let copy else { return nil }
    return Pin1(owning: copy)
  }

  /// Drops this card's value when it is a candidate.
  public func clearCandidate(serial: ChipSerial) {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      if current.entries[serial]?.isCandidate == true {
        current.entries[serial] = nil
      }
    }
  }

  /// Drops this card's value when it is accepted, keeping a staged candidate.
  public func clearAccepted(serial: ChipSerial) {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      if current.entries[serial]?.isAccepted == true {
        current.entries[serial] = nil
      }
    }
  }

  /// A copy of the PIN this card accepted, or nil when none is held.
  public func checkoutAccepted(serial: ChipSerial) -> Pin1? {
    let copy: ZeroizingDigitStore? = storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      guard
        !current.isAcceptedCachingSuppressed,
        let entry = current.entries[serial],
        entry.isAccepted
      else {
        return nil
      }
      return ZeroizingDigitStore(bytes: entry.digits.bytes)
    }
    guard let copy else { return nil }
    return Pin1(owning: copy)
  }

  /// Applies ``Pin1Retention`` to the probe that precedes a PIN-bearing
  /// command: drops this card's accepted value when the probe forbids
  /// holding, and returns whether holding is permitted.
  @discardableResult
  public func retain(after probe: RetryProbeOutcome, serial: ChipSerial) -> Bool {
    retain(after: probe, serial: serial, pristineAllowance: RetryCount.pristineAllowance)
  }

  /// Applies ``Pin1Retention`` under the card's `pristineAllowance`: drops
  /// this card's accepted value when the probe forbids holding, and returns
  /// whether holding is permitted.
  @discardableResult
  public func retain(
    after probe: RetryProbeOutcome,
    serial: ChipSerial,
    pristineAllowance: UInt8
  ) -> Bool {
    guard Pin1Retention.permitsHolding(after: probe, allowance: pristineAllowance) else {
      clearAccepted(serial: serial)
      return false
    }
    return true
  }

  /// Copies `pin` for acceptance by `owner` after VERIFY, or nil when the
  /// probe before it forbids holding (``Pin1Retention``).
  public func acceptance(
    of pin: borrowing Pin1,
    serial: ChipSerial,
    after probe: RetryProbeOutcome,
    owner: Owner
  ) -> Acceptance? {
    acceptance(
      of: pin,
      serial: serial,
      after: probe,
      pristineAllowance: RetryCount.pristineAllowance,
      owner: owner
    )
  }

  /// Copies `pin` for acceptance by `owner` after VERIFY under the card's
  /// `pristineAllowance`, or nil when the probe before it forbids holding.
  public func acceptance(
    of pin: borrowing Pin1,
    serial: ChipSerial,
    after probe: RetryProbeOutcome,
    pristineAllowance: UInt8,
    owner: Owner
  ) -> Acceptance? {
    guard Pin1Retention.permitsHolding(after: probe, allowance: pristineAllowance) else {
      return nil
    }
    return Acceptance(serial: serial, digits: pin.cachedCopy(), owner: owner)
  }

  /// Copies `pin` for acceptance by `owner` before a PIN-opened channel
  /// consumes it; the state that decides holding is known only once the
  /// card has answered (``commit(_:after:)``).
  public func acceptance(
    of pin: borrowing Pin1,
    serial: ChipSerial,
    owner: Owner
  ) -> Acceptance {
    Acceptance(serial: serial, digits: pin.cachedCopy(), owner: owner)
  }

  /// Holds the value as accepted once the card accepted it, when `probe`
  /// permits holding (``Pin1Retention``); otherwise drops this card's
  /// candidate.
  public func commit(_ acceptance: Acceptance, after probe: RetryProbeOutcome) {
    commit(acceptance, after: probe, pristineAllowance: RetryCount.pristineAllowance)
  }

  /// Holds the value as accepted once the card accepted it under
  /// `pristineAllowance`, or drops this card's candidate when holding is forbidden.
  public func commit(
    _ acceptance: Acceptance,
    after probe: RetryProbeOutcome,
    pristineAllowance: UInt8
  ) {
    guard Pin1Retention.permitsHolding(after: probe, allowance: pristineAllowance) else {
      clearCandidate(serial: acceptance.serial)
      return
    }
    commit(acceptance)
  }

  /// Holds the value as accepted once the card verified it, replacing a
  /// candidate for the same card unless the iOS fresh-PIN fence is active.
  public func commit(_ acceptance: Acceptance) {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      if current.isAcceptedCachingSuppressed {
        if current.entries[acceptance.serial]?.isCandidate == true {
          current.entries[acceptance.serial] = nil
        }
        return
      }
      current.entries[acceptance.serial] = Entry(
        digits: acceptance.digits, state: .accepted(owner: acceptance.owner))
    }
  }

  /// Drops this card's value, whatever its state.
  public func clear(serial: ChipSerial) {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      current.entries[serial] = nil
    }
  }

  /// Drops this card's accepted value when `owner` committed it.
  public func clear(serial: ChipSerial, ownedBy owner: Owner) {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      if current.entries[serial]?.state == .accepted(owner: owner) {
        current.entries[serial] = nil
      }
    }
  }

  /// Drops every value.
  public func clearAll() {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      current.entries.removeAll()
    }
  }
}
