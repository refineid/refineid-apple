// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

/// Physical card removal and fresh-insertion clearing behavior in ``Pin1Memory``.
@Suite
internal struct Pin1MemoryRemovalTests {
  private static let digits = "1234"

  private static func serial(_ value: String) throws -> ChipSerial {
    try #require(ChipSerial(value: value))
  }

  private static func pin(_ digits: String) throws -> Pin1 {
    try #require(Pin1(digits: digits))
  }

  @Test
  internal func clearAcceptedDropsValueRegardlessOfOriginalOwner() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    let acceptance = try #require(
      memory.acceptance(
        of: try Self.pin(Self.digits),
        serial: card,
        after: .verified,
        owner: Pin1Memory.Owner()
      )
    )
    memory.commit(acceptance)
    memory.clearAccepted(serial: card)
    #expect(memory.checkoutAccepted(serial: card) == nil)
    #expect(!memory.holdsValue(serial: card))
  }

  @Test
  internal func clearAcceptedPreservesStagedCandidate() throws {
    let memory = Pin1Memory()
    let card = try Self.serial("SYNTHETIC-A")
    #expect(memory.stageCandidate(digits: Self.digits, serial: card, operationID: UUID()))
    memory.clearAccepted(serial: card)
    #expect(memory.holdsValue(serial: card))
    #expect(memory.checkoutCandidate(serial: card) != nil)
  }
}
