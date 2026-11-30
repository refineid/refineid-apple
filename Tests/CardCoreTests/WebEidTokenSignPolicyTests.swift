// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation
import Testing

@testable import CardCore

/// Direct tests for ``WebEidTokenPromptBinding`` and ``WebEidTokenSignPolicy``.
@Suite("Web eID prompt binding and token sign policy")
internal struct WebEidTokenSignPolicyTests {
  private static let deadlineSeconds: TimeInterval = 30

  private static func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("refineid-policy-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test("Prompt binding rejects all ambiguous and mismatched lease transitions")
  internal func promptBindingRejectsAmbiguousAndMismatchedTransitions() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let expiry = now.addingTimeInterval(Self.deadlineSeconds)
    let leaseA = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: Data([0xAA]), expiresAt: expiry
    )
    let leaseB = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: Data([0xBB]), expiresAt: expiry
    )
    let emptySnap = store.inspectLeases(now: { now })
    #expect(store.writeLease(leaseA, now: { now }) == .written)
    let snapA = store.inspectLeases(now: { now })
    store.removeLease(leaseID: leaseA.leaseID)
    #expect(store.writeLease(leaseB, now: { now }) == .written)
    let snapB = store.inspectLeases(now: { now })

    for binding in [
      WebEidTokenPromptBinding.bind(atBegin: emptySnap, atFinish: snapA),
      WebEidTokenPromptBinding.bind(atBegin: snapA, atFinish: emptySnap),
      WebEidTokenPromptBinding.bind(atBegin: snapA, atFinish: snapB),
    ] {
      #expect(binding == .ambiguous)
      for disp in [
        WebEidTokenSignPolicy.Disposition.matched(leaseA), .matched(leaseB),
        .unleased, .indeterminate, .terminated,
      ] {
        #expect(!WebEidTokenSignPolicy.acceptsPrompt(binding, for: disp))
      }
    }
    let bindingA = WebEidTokenPromptBinding.bind(atBegin: snapA, atFinish: snapA)
    #expect(WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .matched(leaseA)))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .matched(leaseB)))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .unleased))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .indeterminate))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(bindingA, for: .terminated))

    let unleasedBinding = WebEidTokenPromptBinding.bind(atBegin: emptySnap, atFinish: emptySnap)
    #expect(unleasedBinding == .unleased)
    #expect(WebEidTokenSignPolicy.acceptsPrompt(unleasedBinding, for: .unleased))
    #expect(!WebEidTokenSignPolicy.acceptsPrompt(unleasedBinding, for: .matched(leaseA)))
    #expect(
      WebEidTokenPromptBinding.bind(atBegin: .failClosed, atFinish: .failClosed) == .ambiguous
    )
  }

  @Test("Policy evaluates fail-closed, foreign-digest, and concurrent multi-lease as indeterminate")
  internal func policyEvaluatesFailClosedForeignAndMultiLeaseAsIndeterminate() throws {
    let dir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WebEidFreshPinLeaseStore(directory: dir)
    let now = Date()
    let expiry = now.addingTimeInterval(Self.deadlineSeconds)
    let digestA = Data([0xAA, 0xBB])
    let digestB = Data([0xCC, 0xDD])
    let leaseA = WebEidFreshPinLease(leaseID: UUID(), signingDigest: digestA, expiresAt: expiry)
    let leaseB = WebEidFreshPinLease(leaseID: UUID(), signingDigest: digestB, expiresAt: expiry)
    #expect(store.writeLease(leaseA, now: { now }) == .written)
    #expect(WebEidTokenSignPolicy.evaluate(snapshot: .failClosed) == .indeterminate)

    let foreignSnap = store.inspectLeases(matchingDigest: digestB, now: { now })
    #expect(WebEidTokenSignPolicy.evaluate(snapshot: foreignSnap) == .indeterminate)

    #expect(store.writeLease(leaseB, now: { now }) == .written)
    let multiSnap = store.inspectLeases(matchingDigest: digestA, now: { now })
    #expect(WebEidTokenSignPolicy.evaluate(snapshot: multiSnap) == .indeterminate)
    #expect(WebEidTokenPromptBinding.bind(atBegin: multiSnap, atFinish: multiSnap) == .ambiguous)
  }

  @Test("Token sign policy mints receipt only for matched lease, fresh PIN, and matching digest")
  internal func tokenSignPolicyReceiptRequiresMatchedLeaseFreshPinAndDigest() throws {
    let digestA = Data([0xAA, 0xBB])
    let digestB = Data([0xCC, 0xDD])
    let leaseA = WebEidFreshPinLease(
      leaseID: UUID(), signingDigest: digestA,
      expiresAt: Date().addingTimeInterval(Self.deadlineSeconds)
    )
    let sig = Data([0xDE, 0xAD])
    let certHash = Data(SHA256.hash(data: Data([0x30, 0x00])))
    for disp in [WebEidTokenSignPolicy.Disposition.unleased, .indeterminate, .terminated] {
      #expect(
        WebEidTokenSignPolicy.makeReceiptIfEligible(
          disposition: disp, verifiedFreshBoundPin: true,
          signingDigest: digestA, signature: sig, certificateSHA256: certHash
        ) == nil
      )
    }
    #expect(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: .matched(leaseA), verifiedFreshBoundPin: false,
        signingDigest: digestA, signature: sig, certificateSHA256: certHash
      ) == nil
    )
    #expect(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: .matched(leaseA), verifiedFreshBoundPin: true,
        signingDigest: digestB, signature: sig, certificateSHA256: certHash
      ) == nil
    )
    let receipt = try #require(
      WebEidTokenSignPolicy.makeReceiptIfEligible(
        disposition: .matched(leaseA), verifiedFreshBoundPin: true,
        signingDigest: digestA, signature: sig, certificateSHA256: certHash
      )
    )
    #expect(receipt.leaseID == leaseA.leaseID && receipt.certificateSHA256 == certHash)
  }
}
