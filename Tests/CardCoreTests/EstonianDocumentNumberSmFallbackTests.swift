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

  private static let encryptionKeyHex = """
    000102030405060708090A0B0C0D0E0F\
    101112131415161718191A1B1C1D1E1F
    """
  private static let macKeyHex = """
    202122232425262728292A2B2C2D2E2F\
    303132333435363738393A3B3C3D3E3F
    """
  private static let successStatus = EstonianEidTestFixture.status(.success)
  private static let endOfFileStatus = EstonianEidTestFixture.status(.endOfFile)
  private static let wrongOffsetStatus = EstonianEidTestFixture.status(.wrongParametersP1P2)
  private static let securityErrorStatus = EstonianEidTestFixture.status(.securityNotSatisfied)
  private static let trailingProbeResponseIndex = 5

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

  private static func hex(_ data: Data) -> String {
    data.map { byte in String(format: "%02X", byte) }.joined()
  }

  private static func makeFallbackChannel(
    exactResponse: Data? = nil,
    trailingResponse: Data? = nil
  ) throws -> ScriptedChannel {
    let docBytes = Data(EstonianEidTestFixture.syntheticDocNumber2025.utf8)
    let commands = try Self.makeCommands()
    var exchanges: [(Data, Data)] = [
      (commands.selectApp, Self.successStatus),
      (commands.selectDoc, Self.successStatus),
      (commands.readProbeCap, Self.endOfFileStatus),
      (commands.readMax, Self.endOfFileStatus),
      (commands.readExact, exactResponse ?? (docBytes + Self.successStatus)),
    ]
    if let trailingResponse {
      exchanges.append((commands.readTrailing, trailingResponse))
    }
    exchanges.append((commands.selectApp, Self.successStatus))
    return ScriptedChannel(exchanges.map { pair in (Self.hex(pair.0), Self.hex(pair.1)) })
  }

  private static func makeSecureMessagingChannel(
    trailingStatus: Data,
    fault: SecureMessagingMirrorCard.Fault
  ) throws -> (channel: SecureMessagingChannel, card: SecureMessagingMirrorCard) {
    let docBytes = Data(EstonianEidTestFixture.syntheticDocNumber2025.utf8)
    let card = SecureMessagingMirrorCard(
      encryptionKey: WireHex.data(Self.encryptionKeyHex),
      macKey: WireHex.data(Self.macKeyHex),
      responses: [
        (payload: Data(), statusWord: Self.successStatus),
        (payload: Data(), statusWord: Self.successStatus),
        (payload: Data(), statusWord: Self.endOfFileStatus),
        (payload: Data(), statusWord: Self.endOfFileStatus),
        (payload: docBytes, statusWord: Self.successStatus),
        (payload: Data(), statusWord: trailingStatus),
        (payload: Data(), statusWord: Self.successStatus),
      ],
      fault: fault
    )
    let keys = try #require(
      PaceSessionKeys(
        encryptionKey: WireHex.data(Self.encryptionKeyHex),
        macKey: WireHex.data(Self.macKeyHex)
      )
    )
    return (SecureMessagingChannel(wrapping: card, sessionKeys: keys), card)
  }

  @Test
  internal func estonian2025DocumentNumberAcceptsEmpty6282And6B00EofProbesOnly() throws {
    #expect(Self.wrongOffsetStatus == Data([0x6B, 0x00]))
    for eofStatus in [Self.endOfFileStatus, Self.wrongOffsetStatus] {
      let channel = try Self.makeFallbackChannel(trailingResponse: eofStatus)
      let operations = CardOperations(channel: channel, numbering: .estonian2025)
      let number = try operations.readEstonian2025DocumentNumber()
      #expect(number.value == EstonianEidTestFixture.syntheticDocNumber2025)
    }
    let emptySuccessChannel = try Self.makeFallbackChannel(trailingResponse: Self.successStatus)
    let emptySuccessOps = CardOperations(channel: emptySuccessChannel, numbering: .estonian2025)
    #expect(throws: CardOperationError.tokenInfoMalformed) {
      _ = try emptySuccessOps.readEstonian2025DocumentNumber()
    }
  }

  @Test
  internal func estonian2025DocumentNumberRejectsTrailingBytesAndTruncatedExactRead() throws {
    let trailingSuccess = Data([UInt8(ascii: "0")]) + Self.successStatus
    let trailingEof = Data([UInt8(ascii: "0")]) + Self.endOfFileStatus
    for trailing in [trailingSuccess, trailingEof] {
      let channel = try Self.makeFallbackChannel(trailingResponse: trailing)
      let operations = CardOperations(channel: channel, numbering: .estonian2025)
      #expect(throws: CardOperationError.tokenInfoMalformed) {
        _ = try operations.readEstonian2025DocumentNumber()
      }
    }
    let truncatedExact = Data("AA00".utf8) + Self.successStatus
    let truncatedChannel = try Self.makeFallbackChannel(exactResponse: truncatedExact)
    let truncatedOps = CardOperations(channel: truncatedChannel, numbering: .estonian2025)
    #expect(throws: CardOperationError.tokenInfoMalformed) {
      _ = try truncatedOps.readEstonian2025DocumentNumber()
    }
  }

  @Test
  internal func estonian2025DocumentNumberPropagatesSecurityErrorEvenWithDiagnosticPayload()
    throws
  {
    for response in [Self.securityErrorStatus, Data([0x01]) + Self.securityErrorStatus] {
      let channel = try Self.makeFallbackChannel(trailingResponse: response)
      let operations = CardOperations(channel: channel, numbering: .estonian2025)
      #expect(throws: CardOperationError.readFailed(.unexpectedStatus(.securityNotSatisfied))) {
        _ = try operations.readEstonian2025DocumentNumber()
      }
    }
  }

  @Test
  internal func estonian2025DocumentNumberFallbackWorksOverAuthenticatedSecureMessaging() throws {
    let expectedLengths: [UInt8?] = [
      nil,
      nil,
      UInt8(DocumentNumber.probeReadCap),
      0,
      UInt8(DocumentNumber.characterCount),
      1,
      nil,
    ]
    for trailingStatus in [Self.endOfFileStatus, Self.wrongOffsetStatus] {
      let (channel, card) = try Self.makeSecureMessagingChannel(
        trailingStatus: trailingStatus,
        fault: .honest
      )
      let operations = CardOperations(channel: channel, numbering: .estonian2025)
      let number = try operations.readEstonian2025DocumentNumber()
      #expect(number.value == EstonianEidTestFixture.syntheticDocNumber2025)
      #expect(card.receivedExpectedLengths == expectedLengths)
    }

    // Corrupting ONLY the trailing EOF probe's MAC (index 5, after selection
    // and exact 9-byte read succeed honestly) must fail closed with macMismatch
    // before the 7th command (re-select) is ever sent.
    let (tamperedChannel, tamperedCard) = try Self.makeSecureMessagingChannel(
      trailingStatus: Self.endOfFileStatus,
      fault: .tamperedMacAt(responseIndex: Self.trailingProbeResponseIndex)
    )
    let tamperedOps = CardOperations(channel: tamperedChannel, numbering: .estonian2025)
    #expect(throws: SecureMessagingChannel.Failure.macMismatch) {
      _ = try tamperedOps.readEstonian2025DocumentNumber()
    }
    #expect(tamperedCard.receivedExpectedLengths.count == Self.trailingProbeResponseIndex + 1)
  }
}
