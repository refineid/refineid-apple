// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Testing

@testable import CardCore
@testable import RefineIDTestHost

/// Proves that Web eID in-session checks (certificate match and retry-floor
/// probe) refuse before transmitting any PIN-bearing VERIFY APDU.
@Suite("Web eID card runner pre-VERIFY ordering")
internal struct WebEidCardRunnerOrderTests {
  // MARK: Nested Types

  private enum Fixtures {
    static let origin = "https://tara.ria.ee"
    static let challengeNonce = String(
      repeating: "B",
      count: WebEidValues.minimumChallengeNonceLength
    )
    static let sampleHash = Data("synthetic-sha384-digest-for-ordering-test-000001".utf8)
    static let syntheticPin1 = "1234"
    static let syntheticPin2 = "123456"
    static let insOffset = 1
    static let lcOffset = 4
    static let lowRetryNibble: UInt8 = 1
    static let retryWordBase: UInt16 = 0x63C0
  }

  /// Wraps a file-system card channel, recording whether any PIN-bearing
  /// VERIFY APDU (INS `0x20` with `Lc > 0`) was transmitted and answering
  /// zero-data retry probes with `remainingAttempts`.
  private final class RecordingCardChannel: CardChannel, @unchecked Sendable {
    private let backing: FileSystemCardChannel
    private let remainingAttempts: UInt8

    private(set) var pinVerifyCount = 0

    var readChunkLength: ReadChunkLength { .plain }

    init(files: [(FileIdentifier, Data)], remainingAttempts: UInt8) {
      backing = FileSystemCardChannel(files: files)
      self.remainingAttempts = remainingAttempts
    }

    func transmit(_ payload: Data) -> Data {
      let bytes = [UInt8](payload)
      if bytes.count > Fixtures.insOffset, bytes[Fixtures.insOffset] == Iso7816Values.insVerify {
        let hasPinData = bytes.count > Fixtures.lcOffset && bytes[Fixtures.lcOffset] > 0
        guard hasPinData else {
          let word = Fixtures.retryWordBase | UInt16(remainingAttempts)
          return Data([
            UInt8(word >> UInt16(Iso7816Values.byteShift)),
            UInt8(word & Iso7816Values.lowByteMask),
          ])
        }
        pinVerifyCount += 1
      }
      return backing.transmit(payload)
    }
  }

  // MARK: Functions

  @Test("Signing refuses wrong card certificate with zero VERIFY APDUs transmitted")
  internal func signRefusesWrongCertificateBeforeVerify() throws {
    let liveCert = try MockCardCertificate.makeCertificate(commonName: "LIVE HOLDER")
    let expectedCert = try MockCardCertificate.makeCertificate(commonName: "OTHER HOLDER")
    let channel = RecordingCardChannel(
      files: [(.signatureCertificate, liveCert)],
      remainingAttempts: RetryCount.pristineAllowance
    )
    let operations = CardOperations(channel: channel)
    let origin = try #require(WebEidOrigin(Fixtures.origin))
    let request = WebEidCommand.SignRequest(
      origin: origin,
      certificateDER: expectedCert,
      hash: Fixtures.sampleHash,
      hashFunction: .sha384,
      lang: nil
    )

    let result = WebEidCardRunner.signInSession(
      operations,
      request: request,
      pinDigits: Fixtures.syntheticPin2,
      policy: .unpinned
    )
    #expect(result == .failure(.certificateMismatch))
    #expect(channel.pinVerifyCount == 0)
  }

  @Test("Authentication refuses at retry floor with zero VERIFY APDUs transmitted")
  internal func authenticateRefusesAtRetryFloorBeforeVerify() throws {
    let liveCert = try MockCardCertificate.makeCertificate(commonName: "LIVE HOLDER")
    let channel = RecordingCardChannel(
      files: [(.authCertificate, liveCert)],
      remainingAttempts: Fixtures.lowRetryNibble
    )
    let operations = CardOperations(channel: channel)
    let origin = try #require(WebEidOrigin(Fixtures.origin))

    let result = WebEidCardRunner.authenticateInSession(
      operations,
      origin: origin,
      challengeNonce: Fixtures.challengeNonce,
      pinDigits: Fixtures.syntheticPin1,
      policy: .unpinned
    )
    guard case .failure(.retryFloorRefused(.refuseLowAttempts, let remaining)) = result else {
      Issue.record("Expected retryFloorRefused(.refuseLowAttempts)")
      return
    }
    #expect(remaining?.attemptsRemaining == Fixtures.lowRetryNibble)
    #expect(channel.pinVerifyCount == 0)
  }

  @Test("Expired or cancelled session policy aborts with zero VERIFY APDUs transmitted")
  internal func expiredOrCancelledPolicyAbortsBeforeVerify() throws {
    let liveCert = try MockCardCertificate.makeCertificate(commonName: "LIVE HOLDER")
    let channel = RecordingCardChannel(
      files: [(.authCertificate, liveCert)],
      remainingAttempts: RetryCount.pristineAllowance
    )
    let operations = CardOperations(channel: channel)
    let origin = try #require(WebEidOrigin(Fixtures.origin))
    let expiredPolicy = WebEidCardRunner.SessionPolicy(
      expectedIdentity: nil,
      expectedChipSerial: nil,
      shouldContinue: { false }
    )

    let result = WebEidCardRunner.authenticateInSession(
      operations,
      origin: origin,
      challengeNonce: Fixtures.challengeNonce,
      pinDigits: Fixtures.syntheticPin1,
      policy: expiredPolicy
    )
    #expect(result == .failure(.cardError))
    #expect(channel.pinVerifyCount == 0)
  }
}
