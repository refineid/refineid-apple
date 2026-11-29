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

  private static let successStatus = EstonianEidTestFixture.status(.success)
  private static let endOfFileStatus = EstonianEidTestFixture.status(.endOfFile)
  private static let wrongOffsetStatus = EstonianEidTestFixture.status(.wrongParametersP1P2)
  private static let securityErrorStatus = EstonianEidTestFixture.status(.securityNotSatisfied)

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

  private static func makeFallbackChannel(
    trailingResponse: Data
  ) throws -> ScriptedChannel {
    let docBytes = Data(EstonianEidTestFixture.syntheticDocNumber2025.utf8)
    let commands = try Self.makeCommands()
    return ScriptedChannel(
      exchanges: [
        (commands.selectApp, Self.successStatus),
        (commands.selectDoc, Self.successStatus),
        (commands.readProbeCap, Self.endOfFileStatus),
        (commands.readMax, Self.endOfFileStatus),
        (commands.readExact, docBytes + Self.successStatus),
        (commands.readTrailing, trailingResponse),
        (commands.selectApp, Self.successStatus),
      ]
    )
  }

  @Test
  internal func estonian2025DocumentNumberFallsBackWithEmpty6282EofProbe() throws {
    let channel = try Self.makeFallbackChannel(trailingResponse: Self.endOfFileStatus)
    let operations = CardOperations(channel: channel, numbering: .estonian2025)
    let number = try operations.readEstonian2025DocumentNumber()
    #expect(number.value == EstonianEidTestFixture.syntheticDocNumber2025)
  }

  @Test
  internal func estonian2025DocumentNumberFallsBackWithEmpty6B00EofProbe() throws {
    let channel = try Self.makeFallbackChannel(trailingResponse: Self.wrongOffsetStatus)
    let operations = CardOperations(channel: channel, numbering: .estonian2025)
    let number = try operations.readEstonian2025DocumentNumber()
    #expect(number.value == EstonianEidTestFixture.syntheticDocNumber2025)
  }

  @Test
  internal func estonian2025DocumentNumberExactFallbackRejectsTrailingByteWithSuccess() throws {
    let trailing = Data([UInt8(ascii: "0")]) + Self.successStatus
    let channel = try Self.makeFallbackChannel(trailingResponse: trailing)
    let operations = CardOperations(channel: channel, numbering: .estonian2025)
    #expect(throws: CardOperationError.tokenInfoMalformed) {
      _ = try operations.readEstonian2025DocumentNumber()
    }
  }

  @Test
  internal func estonian2025DocumentNumberExactFallbackRejectsTrailingByteWith6282() throws {
    let trailing = Data([UInt8(ascii: "0")]) + Self.endOfFileStatus
    let channel = try Self.makeFallbackChannel(trailingResponse: trailing)
    let operations = CardOperations(channel: channel, numbering: .estonian2025)
    #expect(throws: CardOperationError.tokenInfoMalformed) {
      _ = try operations.readEstonian2025DocumentNumber()
    }
  }

  @Test
  internal func estonian2025DocumentNumberExactFallbackPropagatesSecurityErrorOnEofProbe() throws {
    let channel = try Self.makeFallbackChannel(trailingResponse: Self.securityErrorStatus)
    let operations = CardOperations(channel: channel, numbering: .estonian2025)
    #expect(throws: CardOperationError.readFailed(.unexpectedStatus(.securityNotSatisfied))) {
      _ = try operations.readEstonian2025DocumentNumber()
    }
  }
}
