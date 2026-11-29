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
    let acceptance = try #require(
      memory.acceptance(
        of: Self.pin(Self.digits),
        serial: card,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    memory.commit(acceptance)
    memory.clear(serial: card, forReaderInsertion: insertion)
    #expect(!present(memory.checkoutAccepted(serial: card)))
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
    let freshAcceptance = try #require(
      memory.acceptance(
        of: Self.pin(Self.otherDigits),
        serial: card,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    memory.commit(freshAcceptance)

    // Delayed removal callback from the first insertion must not erase the new PIN.
    memory.clear(serial: card, forReaderInsertion: firstInsertion)
    #expect(memory.holdsAccepted(serial: card))
    #expect(present(memory.checkoutAccepted(serial: card)))

    // Removal of the current insertion clears it cleanly.
    memory.clear(serial: card, forReaderInsertion: secondInsertion)
    #expect(!memory.holdsValue(serial: card))
  }
}
