// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

/// Physical card removal and fresh-insertion clearing behavior in ``Pin1Memory``.
@Suite
internal struct Pin1MemoryRemovalTests {
  private static let digits = "1234"
  private static let otherDigits = "654321"

  private static func serial(_ value: String) throws -> ChipSerial {
    try #require(ChipSerial(value: value))
  }

  private static func pin(_ digits: String) -> Pin1 {
    guard let pin = Pin1(digits: digits) else {
      fatalError("test PIN must be valid")
    }
    return pin
  }

  private static func makeAcceptance(
    digits: String,
    serial: ChipSerial,
    readerInsertion: Pin1Memory.ReaderInsertion?,
    in memory: Pin1Memory
  ) throws -> Pin1Memory.Acceptance {
    let acceptance = memory.acceptance(
      of: Self.pin(digits),
      boundTo: Pin1Memory.AcceptanceTarget(
        serial: serial,
        owner: Pin1Memory.Owner(),
        readerInsertion: readerInsertion
      ),
      after: .verified
    )
    return try #require(acceptance)
  }

  /// True when the optional carried a PIN (consuming it either way).
  private func present(_ candidate: consuming Pin1?) -> Bool {
    if let value = candidate {
      _ = value
      return true
    }
    return false
  }

  @Test
  internal func clearDropsAcceptedValueRegardlessOfOriginalOwner() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    let insertion = memory.recordReaderInsertion(serial: card)
    let acceptance = try Self.makeAcceptance(
      digits: Self.digits,
      serial: card,
      readerInsertion: insertion,
      in: memory
    )
    memory.commit(acceptance)
    memory.clear(serial: card, forReaderInsertion: insertion)
    let remaining = present(memory.checkoutAccepted(serial: card))
    #expect(!remaining)
    #expect(!memory.holdsValue(serial: card))
  }

  @Test
  internal func readerInsertionDropsPriorCandidateAndIgnoresStaleRemovalCallback() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    #expect(memory.stageCandidate(digits: Self.digits, serial: card, operationID: UUID()))
    let firstInsertion = memory.recordReaderInsertion(serial: card)
    #expect(!memory.holdsValue(serial: card))

    // Reinsert the same card and commit a fresh PIN under the second insertion.
    let secondInsertion = memory.recordReaderInsertion(serial: card)
    let freshAcceptance = try Self.makeAcceptance(
      digits: Self.otherDigits,
      serial: card,
      readerInsertion: secondInsertion,
      in: memory
    )
    memory.commit(freshAcceptance)

    // Delayed removal callback from the first insertion must not erase the new PIN.
    memory.clear(serial: card, forReaderInsertion: firstInsertion)
    #expect(memory.holdsAccepted(serial: card))
    let stillAccepted = present(memory.checkoutAccepted(serial: card))
    #expect(stillAccepted)
    #expect(memory.holdsAccepted(serial: card))

    // Removal of the current insertion clears it cleanly.
    memory.clear(serial: card, forReaderInsertion: secondInsertion)
    #expect(!memory.holdsValue(serial: card))
  }

  @Test
  internal func lateCommitFromRemovedInsertionIsRejectedEvenWhenPreparedAfterRemoval() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    let firstInsertion = memory.recordReaderInsertion(serial: card)
    let preparedBeforeRemoval = try Self.makeAcceptance(
      digits: Self.digits,
      serial: card,
      readerInsertion: firstInsertion,
      in: memory
    )

    // Physical card removal invalidates firstInsertion.
    memory.clear(serial: card, forReaderInsertion: firstInsertion)
    memory.commit(preparedBeforeRemoval)
    #expect(!memory.holdsAccepted(serial: card))

    // Even if acceptance() is constructed AFTER removal (e.g. rememberOnSuccess
    // running after card removal/reinsertion), binding to the originating
    // `firstInsertion` prevents repopulating PIN memory.
    let preparedAfterRemoval = try Self.makeAcceptance(
      digits: Self.digits,
      serial: card,
      readerInsertion: firstInsertion,
      in: memory
    )
    memory.commit(preparedAfterRemoval)
    #expect(!memory.holdsAccepted(serial: card))

    // Reinsertion under a second insertion still rejects commits bound to firstInsertion,
    // while accepting a fresh commit bound to the active secondInsertion.
    let secondInsertion = memory.recordReaderInsertion(serial: card)
    let preparedAfterReinsertion = try Self.makeAcceptance(
      digits: Self.digits,
      serial: card,
      readerInsertion: firstInsertion,
      in: memory
    )
    memory.commit(preparedAfterReinsertion)
    #expect(!memory.holdsAccepted(serial: card))

    let activeAcceptance = try Self.makeAcceptance(
      digits: Self.otherDigits,
      serial: card,
      readerInsertion: secondInsertion,
      in: memory
    )
    memory.commit(activeAcceptance)
    #expect(memory.holdsAccepted(serial: card))
  }

  @Test("Contactless epoch blocks reader PIN reuse before KVO and rejects pre-reader NFC commits")
  internal func contactlessEpochIsolatesLateReaderRemovalAndPreReaderNfcCommits() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")

    // Prepare an NFC acceptance at epoch 0 before any reader insertion.
    let initialNfcEpoch = memory.recordContactlessAcquisition(serial: card)
    let maybeStale = memory.acceptance(
      of: Self.pin(Self.digits),
      boundTo: Pin1Memory.AcceptanceTarget(
        serial: card, owner: Pin1Memory.Owner(), contactlessEpoch: initialNfcEpoch
      ),
      after: .verified
    )
    let stalePreReaderNfc = try #require(maybeStale)

    // Reader insertion commits a reader-owned PIN; stale pre-reader NFC is
    // rejected immediately, contactless checkout refuses reader PIN before KVO,
    // and recordContactlessAcquisition clears reader ownership and advances epoch.
    let readerInsertion = memory.recordReaderInsertion(serial: card)
    memory.commit(stalePreReaderNfc)
    #expect(!memory.holdsAccepted(serial: card))
    let readerAcceptance = try Self.makeAcceptance(
      digits: Self.digits, serial: card, readerInsertion: readerInsertion, in: memory
    )
    memory.commit(readerAcceptance)
    let leakedBeforeCallback = present(
      memory.checkoutAccepted(serial: card, forContactlessEpoch: initialNfcEpoch)
    )
    #expect(!leakedBeforeCallback)

    let postReaderNfcEpoch = memory.recordContactlessAcquisition(serial: card)
    #expect(!memory.holdsAccepted(serial: card))

    // Stale pre-reader NFC acceptance (epoch 0) stays rejected after transport transition.
    memory.commit(stalePreReaderNfc)
    #expect(!memory.holdsAccepted(serial: card))

    // Fresh NFC commit succeeds, survives late reader KVO, and reader checkout refuses it.
    let maybeFresh = memory.acceptance(
      of: Self.pin(Self.otherDigits),
      boundTo: Pin1Memory.AcceptanceTarget(
        serial: card, owner: Pin1Memory.Owner(), contactlessEpoch: postReaderNfcEpoch
      ),
      after: .verified
    )
    let freshNfcAcceptance = try #require(maybeFresh)
    memory.commit(freshNfcAcceptance)
    memory.clear(serial: card, forReaderInsertion: readerInsertion)
    #expect(memory.holdsAccepted(serial: card, forContactlessEpoch: postReaderNfcEpoch))
    let readerSeesNfcPin = present(
      memory.checkoutAccepted(serial: card, forReaderInsertion: readerInsertion)
    )
    #expect(!readerSeesNfcPin)
  }

  @Test("Explicit clear, clearAccepted, clear(ownedBy:), and clearAll invalidate in-flight commits")
  internal func explicitClearAndClearAllInvalidateInFlightAcceptances() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    let owner = Pin1Memory.Owner()
    let firstInsertion = memory.recordReaderInsertion(serial: card)
    let beforeClear = try Self.makeAcceptance(
      digits: Self.digits, serial: card, readerInsertion: firstInsertion, in: memory
    )
    memory.clear(serial: card)
    memory.commit(beforeClear)
    #expect(!memory.holdsAccepted(serial: card))

    let secondInsertion = memory.recordReaderInsertion(serial: card)
    let beforeClearAccepted = try Self.makeAcceptance(
      digits: Self.digits, serial: card, readerInsertion: secondInsertion, in: memory
    )
    memory.clearAccepted(serial: card)
    memory.commit(beforeClearAccepted)
    #expect(!memory.holdsAccepted(serial: card))

    let thirdInsertion = memory.recordReaderInsertion(serial: card)
    let maybeOwned = memory.acceptance(
      of: Self.pin(Self.otherDigits),
      boundTo: Pin1Memory.AcceptanceTarget(
        serial: card, owner: owner, readerInsertion: thirdInsertion
      ),
      after: .verified
    )
    let ownedAcceptance = try #require(maybeOwned)
    memory.clear(serial: card, ownedBy: owner)
    memory.commit(ownedAcceptance)
    #expect(!memory.holdsAccepted(serial: card))

    let nfcEpoch = memory.recordContactlessAcquisition(serial: card)
    let maybeBeforeClearAll = memory.acceptance(
      of: Self.pin(Self.otherDigits),
      boundTo: Pin1Memory.AcceptanceTarget(
        serial: card, owner: owner, contactlessEpoch: nfcEpoch
      ),
      after: .verified
    )
    let beforeClearAll = try #require(maybeBeforeClearAll)
    memory.clearAll()
    memory.commit(beforeClearAll)
    #expect(!memory.holdsAccepted(serial: card, forContactlessEpoch: nfcEpoch))
  }
}
