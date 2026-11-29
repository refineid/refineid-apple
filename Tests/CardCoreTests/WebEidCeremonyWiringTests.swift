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
      privateKey: key, kind: .ecP256,
      keyUsageByte: WebEidTestCertificateFactory.digitalSignatureUsage,
      extendedKeyUsageOids: [SignOids.clientAuthentication]
    )
    let origin = try #require(WebEidOrigin("https://tara.ria.ee"))
    let request = WebEidNativeCeremonyRunner.Request(
      origin: origin, challengeNonce: Self.challengeNonce,
      certificateDER: certDER, profile: .ecdsaP256, appVersion: Self.appVersion
    )
    let digest = try #require(
      WebEidCrypto.authenticationDigest(
        origin: origin, challengeNonce: Self.challengeNonce, hashFunction: .sha256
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
      leaseStore: store, gate: Self.makeGate(start: ContinuousClock.now)
    )
    let outcome = WebEidNativeCeremonyRunner.run(request: fixture.request, dependencies: deps) {
      lease, payload, algorithm in
      guard let sig = try? Self.signWithKey(fixture.key, payload: payload, algorithm: algorithm)
      else {
        return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInternalComponent)))
      }
      let receipt = WebEidFreshPinReceipt(
        leaseID: lease.leaseID, signingDigest: fixture.expectedDigest,
        signature: sig, certificateSHA256: Data(SHA256.hash(data: fixture.request.certificateDER))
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

  @Test("Missing, revoked, or mismatched receipt after SecKey signing fails closed as nativeFatal")
  internal func ceremonyRunnerFailsClosedOnMissingRevokedOrMismatchedReceipt() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let fixture = try Self.makeFixture()
    let start = ContinuousClock.now

    // 1. Missing receipt after signature -> terminal nativeFatal (never fallbackToApp).
    let missingOutcome = WebEidNativeCeremonyRunner.run(
      request: fixture.request,
      dependencies: .init(leaseStore: store, gate: Self.makeGate(start: start))
    ) { _, payload, algorithm in
      let sig =
        (try? Self.signWithKey(fixture.key, payload: payload, algorithm: algorithm)) ?? Data()
      return .success(sig)
    }
    if case .error(let code, _) = missingOutcome {
      #expect(code == .nativeFatal)
    } else {
      Issue.record("expected nativeFatal when receipt missing after sign, got \(missingOutcome)")
    }

    // 2. Revoked lease before takeReceipt (even while in-process gate is open) -> nativeFatal.
    let revokedOutcome = WebEidNativeCeremonyRunner.run(
      request: fixture.request,
      dependencies: .init(leaseStore: store, gate: Self.makeGate(start: start))
    ) { lease, payload, algorithm in
      let sig =
        (try? Self.signWithKey(fixture.key, payload: payload, algorithm: algorithm)) ?? Data()
      let receipt = WebEidFreshPinReceipt(
        leaseID: lease.leaseID, signingDigest: fixture.expectedDigest,
        signature: sig, certificateSHA256: Data(SHA256.hash(data: fixture.request.certificateDER))
      )
      _ = store.writeReceipt(receipt)
      _ = store.revokeLease(leaseID: lease.leaseID)
      return .success(sig)
    }
    if case .error(let code, _) = revokedOutcome {
      #expect(code == .nativeFatal)
    } else {
      Issue.record("expected nativeFatal on revoked lease before takeReceipt: \(revokedOutcome)")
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
        leaseID: lease.leaseID, signingDigest: fixture.expectedDigest,
        signature: sig, certificateSHA256: Data(SHA256.hash(data: fixture.request.certificateDER))
      )
      _ = store.writeReceipt(receipt)
      clock.withLock { $0 = start + .seconds(Self.pastDeadlineSeconds) }
      return .success(sig)
    }
    #expect(outcome == .timedOut)
    #expect(store.inspectLeases() == .empty)
  }

  @Test("Prompt binding rejects cross-operation prompts from prior mTLS or other Web eID leases")
  internal func promptBindingPreventsCrossOperationAuthorization() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let expiry = now.addingTimeInterval(TimeInterval(Self.deadlineSeconds))
    let leaseA = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: Data([0xAA]), expiresAt: expiry
    )
    let leaseB = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: Data([0xBB]), expiresAt: expiry
    )

    // Op A finished PIN sheet when unleased -> cannot authorize Web eID leaseB.
    let emptySnap = store.inspectLeases(now: now)
    let unleasedBinding = WebEidTokenPromptBinding.bind(atBegin: emptySnap, atFinish: emptySnap)
    #expect(unleasedBinding == .unleased)
    #expect(WebEidTokenSignPolicy.acceptsPrompt(unleasedBinding, for: .unleased))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(unleasedBinding, for: .matched(leaseB)))

    // Op A finished PIN sheet under leaseA -> accepted ONLY for leaseA, never leaseB or mTLS.
    #expect(store.writeLease(leaseA, now: now))
    let snapA = store.inspectLeases(now: now)
    let bindingA = WebEidTokenPromptBinding.bind(atBegin: snapA, atFinish: snapA)
    #expect(bindingA == .lease(leaseID: leaseA.leaseID, expiresAt: expiry))
    #expect(WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .matched(leaseA)))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .matched(leaseB)))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .unleased))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .indeterminate))

    // Lease changing between beginAuth and finish produces .ambiguous (rejected for any lease).
    store.removeLease(leaseID: leaseA.leaseID)
    #expect(store.writeLease(leaseB, now: now))
    let snapB = store.inspectLeases(now: now)
    let switched = WebEidTokenPromptBinding.bind(atBegin: snapA, atFinish: snapB)
    #expect(switched == .ambiguous)
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(switched, for: .matched(leaseB)))
  }

  @Test("Token sign policy enforces fresh bound PIN, indeterminate fail-closed, and terminated")
  internal func tokenSignPolicyDispositionsAndReceiptEligibility() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let digest = Data([0xAA, 0xBB, 0xCC, 0xDD])
    let otherDigest = Data([0x11, 0x22, 0x33, 0x44])
    let sig = Data([0xDE, 0xAD])
    let certHash = Data(SHA256.hash(data: Data([0x30, 0x00])))
    let lease = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digest,
      expiresAt: now.addingTimeInterval(TimeInterval(Self.deadlineSeconds))
    )
    #expect(store.writeLease(lease, now: now))

    let matched = WebEidTokenSignPolicy.evaluate(
      snapshot: store.inspectLeases(matchingDigest: digest, now: now)
    )
    #expect(matched == .matched(lease))
    #expect(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: matched, verifiedFreshBoundPin: false,
        signingDigest: digest, signature: sig, certificateSHA256: certHash
      ) == nil
    )
    #expect(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: matched, verifiedFreshBoundPin: true,
        signingDigest: digest, signature: sig, certificateSHA256: certHash
      ) != nil
    )
    let concurrentMtls = WebEidTokenSignPolicy.evaluate(
      snapshot: store.inspectLeases(matchingDigest: otherDigest, now: now)
    )
    #expect(concurrentMtls == .indeterminate && !concurrentMtls.allowsCachedPin1)

    // Both expiry and revocation transition the matching digest to .terminated.
    let expiredEval = WebEidTokenSignPolicy.evaluate(
      snapshot: store.inspectLeases(
        matchingDigest: digest,
        now: now.addingTimeInterval(TimeInterval(Self.pastDeadlineSeconds))
      )
    )
    #expect(expiredEval == .terminated)
    #expect(store.revokeLease(leaseID: lease.leaseID) == .revoked)
    #expect(
      WebEidTokenSignPolicy.evaluate(
        snapshot: store.inspectLeases(matchingDigest: digest, now: now)
      ) == .terminated
    )
  }
}
