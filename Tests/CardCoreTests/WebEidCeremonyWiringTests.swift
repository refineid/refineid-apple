// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation
import Security
import Testing

@testable import CardCore

#if canImport(Darwin)
  import os
#endif

/// End-to-end wiring tests for ``WebEidNativeCeremonyRunner``,
/// ``WebEidTokenPromptBinding``, and ``WebEidTokenSignPolicy``.
@Suite("Web eID ceremony runner, prompt binding, and token sign policy")
internal struct WebEidCeremonyWiringTests {
  private struct RequestFixture {
    let key: SecKey
    let request: WebEidNativeCeremonyRunner.Request
    let expectedDigest: Data
  }

  private static let challengeNonce = "1234567890abcdef1234567890abcdef1234567890abcdef"
  private static let appVersion = "26.11.29"
  private static let deadlineSeconds: Int64 = 30

  private static func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("refineid-ceremony-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private static func makeFixture(cancelHash: Data? = nil) throws -> RequestFixture {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)
    let certDER = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key, kind: .ecP256,
      keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
      extendedKeyUsageOids: [SignOids.clientAuthentication]
    )
    let origin = try #require(WebEidOrigin("https://tara.ria.ee"))
    let request = WebEidNativeCeremonyRunner.Request(
      origin: origin, challengeNonce: Self.challengeNonce,
      certificateDER: certDER, profile: .ecdsaP256,
      appVersion: Self.appVersion, cancellationKeyHash: cancelHash
    )
    let digest = try #require(
      WebEidCrypto.authenticationDigest(
        origin: origin, challengeNonce: Self.challengeNonce, hashFunction: .sha256
      )
    )
    return RequestFixture(key: key, request: request, expectedDigest: digest)
  }

  private static func signResult(
    _ key: SecKey,
    payload: Data,
    algorithm: SecKeyAlgorithm
  ) -> Result<Data, NSError> {
    var cfError: Unmanaged<CFError>?
    if let sig = SecKeyCreateSignature(key, algorithm, payload as CFData, &cfError) as Data? {
      return .success(sig)
    }
    return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInternalComponent)))
  }

  private static func makeGate(start: ContinuousClock.Instant) -> WebEidCompletionGate {
    WebEidCompletionGate(deadline: start + .seconds(Self.deadlineSeconds), now: { start })
  }

  @Test("Ceremony runner verifies receipt, leaves terminal tombstone, and clears receipt")
  internal func ceremonyRunnerReleasesWithValidReceiptAndLeavesTombstone() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let fixture = try Self.makeFixture()
    let deps = WebEidNativeCeremonyRunner.Dependencies(
      leaseStore: store, gate: Self.makeGate(start: ContinuousClock.now)
    )
    var seenLeaseID: UUID?
    let outcome = WebEidNativeCeremonyRunner.run(request: fixture.request, dependencies: deps) {
      lease, payload, algorithm in
      seenLeaseID = lease.leaseID
      #expect(lease.matches(signingDigest: fixture.expectedDigest))
      #expect(algorithm == .ecdsaSignatureMessageX962SHA256)
      let result = Self.signResult(fixture.key, payload: payload, algorithm: algorithm)
      guard case .success(let sig) = result else { return result }
      let receipt = WebEidFreshPinReceipt(
        leaseID: lease.leaseID, signingDigest: fixture.expectedDigest,
        signature: sig, certificateSHA256: Data(SHA256.hash(data: fixture.request.certificateDER))
      )
      #expect(store.writeReceipt(receipt))
      return .success(sig)
    }
    if case .completed(.authenticate(let token)) = outcome {
      #expect(token.algorithm == WebEidValues.jwsEs256)
    } else {
      Issue.record("expected completed authenticate token, got \(outcome)")
    }
    // Delayed same-digest callback after runner cleanup still sees .terminated.
    let snap = store.inspectLeases(matchingDigest: fixture.expectedDigest)
    #expect(!snap.hasActiveLease && snap.matchedTerminatedLease)
    #expect(store.takeReceipt(leaseID: try #require(seenLeaseID)) == nil)
  }

  @Test("Runner rejects missing, revoked, and field-mismatched receipts as nativeFatal")
  internal func ceremonyRunnerFailsClosedOnMissingRevokedAndMismatchedReceipts() throws {
    let fixture = try Self.makeFixture()
    let start = ContinuousClock.now
    let validCertHash = Data(SHA256.hash(data: fixture.request.certificateDER))
    let cases: [(WebEidFreshPinLeaseStore, WebEidFreshPinLease, Data) -> Void] = [
      { _, _, _ in
        // Missing receipt after SecKeyCreateSignature succeeded.
      },
      { store, lease, sig in
        let rec = WebEidFreshPinReceipt(
          leaseID: lease.leaseID, signingDigest: fixture.expectedDigest,
          signature: sig, certificateSHA256: validCertHash
        )
        #expect(store.writeReceipt(rec))
        #expect(store.revokeLease(leaseID: lease.leaseID) == .revoked)
      },
      { store, lease, sig in
        let wrongSig = WebEidFreshPinReceipt(
          leaseID: lease.leaseID, signingDigest: fixture.expectedDigest,
          signature: sig + Data([0x00]), certificateSHA256: validCertHash
        )
        #expect(store.writeReceipt(wrongSig))
      },
      { store, lease, sig in
        let wrongCert = WebEidFreshPinReceipt(
          leaseID: lease.leaseID, signingDigest: fixture.expectedDigest,
          signature: sig, certificateSHA256: Data(SHA256.hash(data: Data([0x30, 0x00])))
        )
        #expect(store.writeReceipt(wrongCert))
      },
    ]
    for inject in cases {
      let dir = try Self.makeTempDirectory()
      defer { try? FileManager.default.removeItem(at: dir) }
      let store = WebEidFreshPinLeaseStore(directory: dir)
      var ranSign = false
      let outcome = WebEidNativeCeremonyRunner.run(
        request: fixture.request,
        dependencies: .init(leaseStore: store, gate: Self.makeGate(start: start))
      ) { lease, payload, algorithm in
        ranSign = true
        let result = Self.signResult(fixture.key, payload: payload, algorithm: algorithm)
        if case .success(let sig) = result { inject(store, lease, sig) }
        return result
      }
      #expect(ranSign)
      if case .error(let code, _) = outcome {
        #expect(code == .nativeFatal)
      } else {
        Issue.record("expected nativeFatal, got \(outcome)")
      }
    }
  }

  @Test("Runner rejects QES certificate before publishing a lease or calling sign")
  internal func runnerRejectsQesCertificateBeforeLeaseOrSign() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let qesKey = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)
    let qesCert = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: qesKey, kind: .ecP256,
      keyUsageByte: WebEidTestCertificateFactory.nonRepudiationUsage
    )
    let qesRequest = WebEidNativeCeremonyRunner.Request(
      origin: try #require(WebEidOrigin("https://tara.ria.ee")),
      challengeNonce: Self.challengeNonce, certificateDER: qesCert,
      profile: .ecdsaP256, appVersion: Self.appVersion
    )
    var calledSign = false
    let outcome = WebEidNativeCeremonyRunner.run(
      request: qesRequest,
      dependencies: .init(leaseStore: store, gate: Self.makeGate(start: ContinuousClock.now))
    ) { _, _, _ in
      calledSign = true
      return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInternalComponent)))
    }
    if case .error(let code, _) = outcome {
      #expect(code == .nativeFatal)
    } else {
      Issue.record("expected nativeFatal for QES cert, got \(outcome)")
    }
    #expect(!calledSign && !store.inspectLeases().hasActiveLease)
  }

  @Test("Runner honors cross-process early cancel and blocks fallback after revoke")
  internal func runnerHonorsCrossProcessCancelAndBlocksFallbackAfterRevoke() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let start = ContinuousClock.now
    let cancelHash = WebEidFreshPinLease.cancellationKeyHash(
      requestId: "req-xproc", origin: "https://tara.ria.ee", tabId: 4
    )
    let cancelledFixture = try Self.makeFixture(cancelHash: cancelHash)
    store.recordCancellation(cancellationKeyHash: cancelHash)
    var calledSign = false
    let preCancelled = WebEidNativeCeremonyRunner.run(
      request: cancelledFixture.request,
      dependencies: .init(leaseStore: store, gate: Self.makeGate(start: start))
    ) { _, _, _ in
      calledSign = true
      return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound)))
    }
    if case .error(let code, _) = preCancelled {
      #expect(code == .userCancelled)
    } else {
      Issue.record("expected userCancelled for pre-cancelled request, got \(preCancelled)")
    }
    #expect(!calledSign)

    let liveFixture = try Self.makeFixture()
    let midRevoke = WebEidNativeCeremonyRunner.run(
      request: liveFixture.request,
      dependencies: .init(leaseStore: store, gate: Self.makeGate(start: start))
    ) { lease, _, _ in
      #expect(store.revokeLease(leaseID: lease.leaseID) == .revoked)
      return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound)))
    }
    if case .error(let code, _) = midRevoke {
      #expect(code == .userCancelled)
    } else {
      Issue.record("expected userCancelled instead of fallback after revoke, got \(midRevoke)")
    }
  }

  @Test("Runner withholds token and cleans receipt when deadline passes mid-sign")
  internal func runnerWithholdsTokenAndCleansReceiptOnMidSignTimeout() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let fixture = try Self.makeFixture()
    let start = ContinuousClock.now
    let clock = OSAllocatedUnfairLock(initialState: start)
    let gate = WebEidCompletionGate(
      deadline: start + .seconds(Self.deadlineSeconds),
      now: { clock.withLock { $0 } }
    )
    var seenLeaseID: UUID?
    let outcome = WebEidNativeCeremonyRunner.run(
      request: fixture.request,
      dependencies: .init(leaseStore: store, gate: gate)
    ) { lease, payload, algorithm in
      seenLeaseID = lease.leaseID
      let result = Self.signResult(fixture.key, payload: payload, algorithm: algorithm)
      if case .success(let sig) = result {
        let receipt = WebEidFreshPinReceipt(
          leaseID: lease.leaseID, signingDigest: fixture.expectedDigest,
          signature: sig, certificateSHA256: Data(SHA256.hash(data: fixture.request.certificateDER))
        )
        #expect(store.writeReceipt(receipt))
      }
      clock.withLock { $0 = start + .seconds(Self.deadlineSeconds + 1) }
      return result
    }
    if case .timedOut = outcome {
      let snap = store.inspectLeases(matchingDigest: fixture.expectedDigest)
      #expect(!snap.hasActiveLease && snap.matchedTerminatedLease)
      #expect(store.takeReceipt(leaseID: try #require(seenLeaseID)) == nil)
    } else {
      Issue.record("expected timedOut after mid-sign deadline crossing, got \(outcome)")
    }
  }
}
