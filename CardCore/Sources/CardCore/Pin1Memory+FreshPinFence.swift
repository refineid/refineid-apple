// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation

/// Single-lock iOS fresh-PIN fence and reader-insertion generation tracking for
/// ``Pin1Memory``.
extension Pin1Memory {
  /// Synchronizes the iOS fresh-PIN fence under the memory lock.
  ///
  /// Returns `true` when a `begin` or `end` signal cleared cached state so
  /// callers can also reset companion transient state such as pending-sign markers.
  @discardableResult
  public func syncFreshPinFence() -> Bool {
    storage.withLock { current in
      syncFreshPinFenceLocked(&current)
    }
  }

  /// Records a fresh physical reader insertion for `serial`, clears any prior
  /// accepted or staged PIN 1 for that card, and returns its generation token.
  public func recordReaderInsertion(serial: ChipSerial) -> ReaderInsertion {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      current.entries[serial] = nil
      let next = (current.readerGenerations[serial] ?? 0) &+ 1
      current.readerGenerations[serial] = next
      return ReaderInsertion(generation: next)
    }
  }

  /// Drops this card's value only when `insertion` is still the latest
  /// physical reader insertion for `serial` (so a delayed removal callback
  /// from a prior insertion never erases a PIN entered after reinsertion).
  public func clear(serial: ChipSerial, forReaderInsertion insertion: ReaderInsertion) {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      guard current.readerGenerations[serial] == insertion.generation else { return }
      current.entries[serial] = nil
    }
  }

  /// Whether this card currently holds a card-verified accepted PIN 1.
  public func holdsAccepted(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      guard !current.isAcceptedCachingSuppressed else { return false }
      return current.entries[serial]?.isAccepted == true
    }
  }

  /// Whether this card currently holds a typed, unverified candidate PIN 1.
  public func holdsCandidate(serial: ChipSerial) -> Bool {
    storage.withLock { current in
      _ = syncFreshPinFenceLocked(&current)
      Self.dropCandidates(in: &current.entries, except: serial)
      return current.entries[serial]?.isCandidate == true
    }
  }

  /// Polls the fresh-PIN fence inside the memory lock.
  ///
  /// Ensures no read, stage, or commit can observe or consume a trigger
  /// without atomically clearing cached state.
  internal func syncFreshPinFenceLocked(_ current: inout Storage) -> Bool {
    let begin = fence.checkBegin()
    let end = fence.checkEnd()
    if begin == .failed || end == .failed {
      current.failClosed = true
      current.freshPinFenceDeadline = nil
      // Drop accepted values to disable silent reuse while keeping any
      // freshly staged one-use candidate needed by an active NFC operation.
      current.entries = current.entries.filter { _, entry in !entry.isAccepted }
      return false
    }
    if begin == .triggered {
      current.entries.removeAll()
      current.freshPinFenceDeadline = fence.now() + fence.maximumFenceDuration
      return true
    }
    if end == .triggered {
      current.entries.removeAll()
      current.freshPinFenceDeadline = nil
      return true
    }
    if let deadline = current.freshPinFenceDeadline, fence.now() >= deadline {
      current.freshPinFenceDeadline = nil
    }
    if current.isAcceptedCachingSuppressed {
      current.entries = current.entries.filter { _, entry in !entry.isAccepted }
    }
    return false
  }
}
