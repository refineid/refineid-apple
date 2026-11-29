// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation
import Security
import Testing

@testable import CardCore

#if canImport(Darwin)
  import os
#endif

/// End-to-end wiring tests for ``WebEidNativeCeremonyRunner`` (Safari-side
/// receipt gating and guaranteed lease cleanup) and ``WebEidTokenSignPolicy``
/// (token-side fresh-PIN, revocation, and fail-closed disposition).
@Suite("Web eID ceremony runner and token sign policy wiring")
internal struct WebEidCeremonyWiringTests {
  private struct RequestFixture {
    let key: SecKey
    let request: WebEidNativeCeremonyRunner.Request
    let expectedDigest: Data
  }

  private static let challengeNonce = "1234567890abcdef1234567890abcdef1234567890abcdef"
  private static let appVersion = "26.11.29"
  private static let deadlineSeconds: Int64 = 30
  private static let pastDeadlineSeconds: Int64 = 35

  private static func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("refineid-ceremony-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private static func makeFixture() throws -> RequestFixture {
    let key = try WebEidTestCertificateFactory.makeEphemeralKey(.ecP256)
    let certDER = try WebEidTestCertificateFactory.makeSelfSignedCertificate(
      privateKey: key,
      kind: .ecP256,
      keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
      extendedKeyUsageOids: [SignOids.clientAuthentication]
    )
    let origin = try #require(WebEidOrigin("https://tara.ria.ee"))
    let request = WebEidNativeCeremonyRunner.Request(
      origin: origin,
      challengeNonce: Self.challengeNonce,
      certificateDER: certDER,
      profile: .ecdsaP256,
      appVersion: Self.appVersion
    )
    let digest = try #require(
      WebEidCrypto.authenticationDigest(
        origin: origin,
        challengeNonce: Self.challengeNonce,
        hashFunction: .sha256
      )
    )
    return RequestFixture(key: key, request: request, expectedDigest: digest)
  }

  private static func signWithKey(
    _ key: SecKey,
    payload: Data,
    algorithm: SecKeyAlgorithm
  ) throws -> Data {
    var cfError: Unmanaged<CFError>?
    return try #require(
      SecKeyCreateSignature(key, algorithm, payload as CFData, &cfError) as Data?
    )
  }

  private static func makeGate(start: ContinuousClock.Instant) -> WebEidCompletionGate {
    WebEidCompletionGate(deadline: start + .seconds(Self.deadlineSeconds), now: { start })
  }

  @Test("Ceremony runner releases verified response only with valid receipt and cleans up lease")
  internal func ceremonyRunnerReleasesOnlyWithValidReceipt() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let fixture = try Self.makeFixture()
    let deps = WebEidNativeCeremonyRunner.Dependencies(
      leaseStore: store,
      gate: Self.makeGate(start: ContinuousClock.now)
    )
    let outcome = WebEidNativeCeremonyRunner.run(request: fixture.request, dependencies: deps) {
      lease, payload, algorithm in
      guard let sig = try? Self.signWithKey(fixture.key, payload: payload, algorithm: algorithm)
      else {
        return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInternalComponent)))
      }
      let receipt = WebEidFreshPinReceipt(
        leaseID: lease.leaseID,
        signingDigest: fixture.expectedDigest,
        signature: sig,
        certificateSHA256: Data(SHA256.hash(data: fixture.request.certificateDER))
      )
      _ = store.writeReceipt(receipt)
      return .success(sig)
    }
    if case .completed(.authenticate(let token)) = outcome {
      #expect(token.algorithm == WebEidValues.jwsEs256)
    } else {
      Issue.record("expected completed authenticate token, got \(outcome)")
    }
    #expect(store.inspectLeases() == .empty)
  }

  @Test("Ceremony runner withholds signature when receipt is missing or mismatched")
  internal func ceremonyRunnerWithholdsWithoutOrWithMismatchedReceipt() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let fixture = try Self.makeFixture()
    let start = ContinuousClock.now

    let missingOutcome = WebEidNativeCeremonyRunner.run(
      request: fixture.request,
      dependencies: .init(leaseStore: store, gate: Self.makeGate(start: start))
    ) { _, payload, algorithm in
      let sig =
        (try? Self.signWithKey(fixture.key, payload: payload, algorithm: algorithm)) ?? Data()
      return .success(sig)
    }
    if case .fallbackToApp = missingOutcome {
      // Expected fail-closed handoff when fresh-PIN receipt is absent.
    } else {
      Issue.record("expected fallbackToApp when receipt missing, got \(missingOutcome)")
    }
    #expect(store.inspectLeases() == .empty)

    let wrongReceiptOutcome = WebEidNativeCeremonyRunner.run(
      request: fixture.request,
      dependencies: .init(leaseStore: store, gate: Self.makeGate(start: start))
    ) { lease, payload, algorithm in
      let sig =
        (try? Self.signWithKey(fixture.key, payload: payload, algorithm: algorithm)) ?? Data()
      let forged = WebEidFreshPinReceipt(
        leaseID: lease.leaseID,
        signingDigest: fixture.expectedDigest,
        signature: Data([0x00, 0x01]),
        certificateSHA256: Data(SHA256.hash(data: fixture.request.certificateDER))
      )
      _ = store.writeReceipt(forged)
      return .success(sig)
    }
    if case .error(let code, _) = wrongReceiptOutcome {
      #expect(code == .nativeFatal)
    } else {
      Issue.record("expected nativeFatal on mismatched receipt, got \(wrongReceiptOutcome)")
    }
    #expect(store.inspectLeases() == .empty)
  }

  @Test("Ceremony runner withholds signature and removes lease when deadline expires mid-sign")
  internal func ceremonyRunnerWithholdsSignatureAfterTimeout() throws {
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
    let outcome = WebEidNativeCeremonyRunner.run(
      request: fixture.request,
      dependencies: .init(leaseStore: store, gate: gate)
    ) { lease, payload, algorithm in
      let sig =
        (try? Self.signWithKey(fixture.key, payload: payload, algorithm: algorithm)) ?? Data()
      let receipt = WebEidFreshPinReceipt(
        leaseID: lease.leaseID,
        signingDigest: fixture.expectedDigest,
        signature: sig,
        certificateSHA256: Data(SHA256.hash(data: fixture.request.certificateDER))
      )
      _ = store.writeReceipt(receipt)
      clock.withLock { $0 = start + .seconds(Self.pastDeadlineSeconds) }
      return .success(sig)
    }
    #expect(outcome == .timedOut)
    #expect(store.inspectLeases() == .empty)
  }

  @Test("Token sign policy distinguishes unleased mTLS from matched fresh-PIN Web eID leases")
  internal func tokenSignPolicyUnleasedAndMatchedDispositions() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digest = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let sig = Data([0xDE, 0xAD])
    let certHash = Data(SHA256.hash(data: Data([0x30, 0x00])))

    let unleased = WebEidTokenSignPolicy.evaluate(
      snapshot: store.inspectLeases(matchingDigest: digest, now: now)
    )
    #expect(unleased == .unleased)
    #expect(unleased.allowsCachedPin1 && unleased.allowsUnleasedCandidate)
    #expect(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: unleased, usedFreshPin: true, signingDigest: digest,
        signature: sig, certificateSHA256: certHash
      ) == nil
    )

    let lease = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digest,
      expiresAt: now.addingTimeInterval(TimeInterval(Self.deadlineSeconds))
    )
    #expect(store.writeLease(lease, now: now))
    let matched = WebEidTokenSignPolicy.evaluate(
      snapshot: store.inspectLeases(matchingDigest: digest, now: now)
    )
    #expect(matched == .matched(lease))
    #expect(!matched.allowsCachedPin1 && !matched.allowsUnleasedCandidate)
    #expect(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: matched, usedFreshPin: false, signingDigest: digest,
        signature: sig, certificateSHA256: certHash
      ) == nil
    )
    #expect(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: matched, usedFreshPin: true, signingDigest: digest,
        signature: sig, certificateSHA256: certHash
      ) != nil
    )
  }

  @Test("Token sign policy fails closed on concurrent indeterminate digests and revoked leases")
  internal func tokenSignPolicyIndeterminateAndRevokedDispositions() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let webEidDigest = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let mtlsDigest = Data([0x11, 0x22, 0x33, 0x44])
    let sig = Data([0xDE, 0xAD])
    let certHash = Data(SHA256.hash(data: Data([0x30, 0x00])))
    let lease = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: webEidDigest,
      expiresAt: now.addingTimeInterval(TimeInterval(Self.deadlineSeconds))
    )
    #expect(store.writeLease(lease, now: now))

    let concurrentMtls = WebEidTokenSignPolicy.evaluate(
      snapshot: store.inspectLeases(matchingDigest: mtlsDigest, now: now)
    )
    #expect(concurrentMtls == .indeterminate)
    #expect(!concurrentMtls.allowsCachedPin1)
    #expect(!concurrentMtls.allowsUnleasedCandidate)

    #expect(store.revokeLease(leaseID: lease.leaseID))
    let revoked = WebEidTokenSignPolicy.evaluate(
      snapshot: store.inspectLeases(matchingDigest: webEidDigest, now: now)
    )
    #expect(revoked == .revoked)
    #expect(!revoked.allowsCachedPin1)
    #expect(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: revoked,
        usedFreshPin: true,
        signingDigest: webEidDigest,
        signature: sig,
        certificateSHA256: certHash
      ) == nil
    )
  }
}
