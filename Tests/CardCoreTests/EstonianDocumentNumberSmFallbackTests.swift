// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore

/// Exact-length READ BINARY fallback for EstEID 2025 `EF.5007` when Secure
/// Messaging rejects both `Le=10` and `Le=0` with empty `6282`.
@Suite
internal struct EstonianDocumentNumberSmFallbackTests {
  private struct FallbackCommands {
    let selectApp: Data
    let selectDoc: Data
    let readProbeCap: Data
    let readMax: Data
    let readExact: Data
    let readTrailing: Data
  }

  private static let successStatus = Data([0x90, 0x00])
  private static let endOfFileStatus = Data([0x62, 0x82])

  private static func makeCommands() throws -> FallbackCommands {
    let selectApp = CommandApdu.selectApplication(.fineidApplication).encoded
    let selectDoc = try #require(
      CommandApdu.selectByPath([.estonianDocumentDataDirectory, .estonianDocumentNumberPlain])
    ).encoded
    let readProbeCap = CommandApdu.readBinary(
      offset: try #require(ReadOffset(value: .zero)),
      expectedLength: try #require(ExpectedResponseLength(count: DocumentNumber.probeReadCap))
    ).encoded
    let readMax = CommandApdu.readBinary(
      offset: try #require(ReadOffset(value: .zero)),
      expectedLength: try #require(ExpectedResponseLength(count: ExpectedResponseLength.maximum))
    ).encoded
    let readExact = CommandApdu.readBinary(
      offset: try #require(ReadOffset(value: .zero)),
      expectedLength: try #require(ExpectedResponseLength(count: DocumentNumber.characterCount))
    ).encoded
    let readTrailing = CommandApdu.readBinary(
      offset: try #require(ReadOffset(value: UInt16(DocumentNumber.characterCount))),
      expectedLength: try #require(ExpectedResponseLength(count: 1))
    ).encoded
    return FallbackCommands(
      selectApp: selectApp,
      selectDoc: selectDoc,
      readProbeCap: readProbeCap,
      readMax: readMax,
      readExact: readExact,
      readTrailing: readTrailing
    )
  }

  @Test
  internal func estonian2025DocumentNumberFallsBackToExactLengthAfterEmptyEofOverSm() throws {
    let docBytes = Data(EstonianEidTestFixture.syntheticDocNumber2025.utf8)
    let commands = try Self.makeCommands()
    let channel = ScriptedChannel(
      exchanges: [
        (commands.selectApp, Self.successStatus),
        (commands.selectDoc, Self.successStatus),
        (commands.readProbeCap, Self.endOfFileStatus),
        (commands.readMax, Self.endOfFileStatus),
        (commands.readExact, docBytes + Self.successStatus),
        (commands.readTrailing, Self.endOfFileStatus),
        (commands.selectApp, Self.successStatus),
      ]
    )
    let operations = CardOperations(channel: channel, numbering: .estonian2025)
    let number = try operations.readEstonian2025DocumentNumber()
    #expect(number.value == EstonianEidTestFixture.syntheticDocNumber2025)
  }

  @Test
  internal func estonian2025DocumentNumberExactFallbackRejectsTrailingByte() throws {
    let docBytes = Data(EstonianEidTestFixture.syntheticDocNumber2025.utf8)
    let commands = try Self.makeCommands()
    let channel = ScriptedChannel(
      exchanges: [
        (commands.selectApp, Self.successStatus),
        (commands.selectDoc, Self.successStatus),
        (commands.readProbeCap, Self.endOfFileStatus),
        (commands.readMax, Self.endOfFileStatus),
        (commands.readExact, docBytes + Self.successStatus),
        (commands.readTrailing, Data([UInt8(ascii: "0")]) + Self.successStatus),
        (commands.selectApp, Self.successStatus),
      ]
    )
    let operations = CardOperations(channel: channel, numbering: .estonian2025)
    #expect(throws: CardOperationError.tokenInfoMalformed) {
      _ = try operations.readEstonian2025DocumentNumber()
    }
  }
}
