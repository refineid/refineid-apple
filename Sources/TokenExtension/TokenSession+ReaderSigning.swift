// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation

extension TokenSession {
  internal static func elapsed(since instant: ContinuousClock.Instant) -> String {
    TraceTiming.milliseconds(instant.duration(to: ContinuousClock.now))
  }

  internal func captureReaderPrompt(
    digits: String,
    operationID: UUID,
    beginSnapshot: WebEidFreshPinLeaseStore.ActiveLeaseSnapshot
  ) {
    let finishSnapshot = currentLeaseSnapshot()
    let binding = WebEidTokenPromptBinding.bind(atBegin: beginSnapshot, atFinish: finishSnapshot)
    storeCollectedPrompt(digits: digits, operationID: operationID, binding: binding)
  }

  internal func captureFieldPrompt(
    digits: String,
    serial: ChipSerial,
    operationID: UUID,
    beginSnapshot: WebEidFreshPinLeaseStore.ActiveLeaseSnapshot
  ) {
    let finishSnapshot = currentLeaseSnapshot()
    Pin1Memory.shared.removeLeasedCandidates(leaseIDs: finishSnapshot.terminatedLeaseIDs)
    PendingSigningState.shared.clear(serial: serial, leaseIDs: finishSnapshot.terminatedLeaseIDs)
    let binding = WebEidTokenPromptBinding.bind(atBegin: beginSnapshot, atFinish: finishSnapshot)
    // Stage lease-bound NFC prompts directly into Pin1Memory keyed by leaseID so
    // CTK recreating the TokenSession before `sign` preserves the bound PIN.
    if case .lease(let leaseID, let expiresAt) = binding {
      let target = Pin1Memory.LeasedTarget(
        serial: serial,
        operationID: operationID,
        leaseID: leaseID,
        expiresAt: expiresAt
      )
      if Pin1Memory.shared.stageLeasedCandidate(digits: digits, for: target) {
        PendingSigningState.shared.recordPendingSign(serial: serial, leaseID: leaseID)
      }
      return
    }
    storeCollectedPrompt(digits: digits, operationID: operationID, binding: binding)
  }

  internal func storeCollectedPrompt(
    digits: String,
    operationID: UUID,
    binding: WebEidTokenPromptBinding
  ) {
    guard !digits.isEmpty else { return }
    promptLock.lock()
    collectedPrompt = CollectedPrompt(digits: digits, operationID: operationID, binding: binding)
    didRejectFieldReuse = false
    promptLock.unlock()
  }

  internal func cancelCollectedPrompt(operationID: UUID) {
    promptLock.lock()
    if collectedPrompt?.operationID == operationID {
      collectedPrompt = nil
    }
    promptLock.unlock()
  }

  internal func takeCollectedPrompt() -> CollectedPrompt? {
    promptLock.lock()
    let prompt = collectedPrompt
    collectedPrompt = nil
    promptLock.unlock()
    return prompt
  }

  internal func markFieldReuseRejected() {
    promptLock.lock()
    didRejectFieldReuse = true
    promptLock.unlock()
  }

  internal func consumeFieldReuseRejection() -> Bool {
    promptLock.lock()
    let rejected = didRejectFieldReuse
    didRejectFieldReuse = false
    promptLock.unlock()
    return rejected
  }

  internal func currentLeaseSnapshot() -> WebEidFreshPinLeaseStore.ActiveLeaseSnapshot {
    currentLeaseSnapshot(matchingDigest: nil)
  }

  internal func currentLeaseSnapshot(
    matchingDigest signingDigest: Data?
  ) -> WebEidFreshPinLeaseStore.ActiveLeaseSnapshot {
    #if os(iOS)
      WebEidFreshPinLeaseStore.shared.inspectLeases(matchingDigest: signingDigest)
    #else
      .empty
    #endif
  }

  internal func isLeaseStillActive(_ lease: WebEidFreshPinLease, matchingDigest digest: Data)
    -> Bool
  {
    #if os(iOS)
      WebEidFreshPinLeaseStore.shared.isLeaseActive(leaseID: lease.leaseID, matchingDigest: digest)
    #else
      false
    #endif
  }

  internal func writeFreshPinReceipt(_ receipt: WebEidFreshPinReceipt) -> Bool {
    #if os(iOS)
      WebEidFreshPinLeaseStore.shared.writeReceipt(receipt)
    #else
      false
    #endif
  }

  internal func hasReusableFieldPin(for token: Token) -> Bool {
    let serial = token.chipSerial
    let leaseSnapshot = currentLeaseSnapshot()
    Pin1Memory.shared.removeLeasedCandidates(leaseIDs: leaseSnapshot.terminatedLeaseIDs)
    PendingSigningState.shared.clear(serial: serial, leaseIDs: leaseSnapshot.terminatedLeaseIDs)
    if leaseSnapshot.hasIncompleteInspection {
      return false
    }
    if leaseSnapshot.hasActiveLease {
      guard
        let pendingLease = PendingSigningState.shared.pendingLeaseID(
          for: serial,
          matching: leaseSnapshot.activeLeaseIDs
        )
      else {
        return false
      }
      return Pin1Memory.shared.holdsLeasedCandidate(serial: serial, leaseID: pendingLease)
    }
    let hasAccepted =
      token.contactlessEpoch.map { epoch in
        Pin1Memory.shared.holdsAccepted(serial: serial, forContactlessEpoch: epoch)
      } ?? Pin1Memory.shared.holdsAccepted(serial: serial)
    return hasAccepted
      || (PendingSigningState.shared.isPendingSign(serial: serial, leaseID: nil)
        && Pin1Memory.shared.holdsUnleasedCandidate(serial: serial))
  }

  internal func clearPendingSign(
    for serial: ChipSerial,
    disposition: WebEidTokenSignPolicy.Disposition
  ) {
    switch disposition {
    case .matched(let lease):
      PendingSigningState.shared.clear(serial: serial, leaseID: lease.leaseID)

    case .unleased:
      PendingSigningState.shared.clear(serial: serial, leaseID: nil)

    case .indeterminate, .terminated:
      break
    }
  }

  internal func makeLeaseGuard(
    disposition: WebEidTokenSignPolicy.Disposition,
    digest: Data,
    serial: ChipSerial
  ) -> () throws -> Void {
    guard case .matched(let lease) = disposition else {
      return ReaderSignature.PinPolicy.unguarded
    }
    return { [self] in
      guard isLeaseStillActive(lease, matchingDigest: digest) else {
        Pin1Memory.shared.removeLeasedCandidates(leaseIDs: [lease.leaseID])
        PendingSigningState.shared.clear(serial: serial, leaseID: lease.leaseID)
        throw TokenError.userCancelled
      }
    }
  }

  /// The signature taken through a reader, in one exclusive session opened here.
  internal func signThroughReader(
    token: Token,
    unsealingWith unsealing: CardUnsealing,
    prompt: CollectedPrompt?,
    request: SignRequest
  ) throws -> Data {
    let leaseSnapshot = currentLeaseSnapshot(matchingDigest: request.digest)
    Pin1Memory.shared.removeLeasedCandidates(leaseIDs: leaseSnapshot.terminatedLeaseIDs)
    PendingSigningState.shared.clear(
      serial: token.chipSerial,
      leaseIDs: leaseSnapshot.terminatedLeaseIDs
    )
    let disposition = WebEidTokenSignPolicy.evaluate(snapshot: leaseSnapshot)
    if disposition == .terminated {
      throw TKError(.canceledByUser)
    }
    let boundPrompt = prompt.flatMap { candidate in
      WebEidTokenSignPolicy.acceptsPrompt(candidate.binding, for: disposition) ? candidate : nil
    }
    if case .matched = disposition, boundPrompt == nil {
      throw TKError(.authenticationNeeded)
    }
    let guardCheck = makeLeaseGuard(
      disposition: disposition,
      digest: request.digest,
      serial: token.chipSerial
    )
    let pinPolicy = ReaderSignature.PinPolicy(
      enteredPin: boundPrompt?.digits,
      allowCachedPin1: disposition.allowsCachedPin1,
      beforePinCommand: guardCheck,
      beforeSignCommand: guardCheck
    )
    let smartCard = try requestedSmartCard()
    let outcome = try executeReaderSign(
      smartCard: smartCard,
      unsealingWith: unsealing,
      pinPolicy: pinPolicy,
      request: request,
      token: token
    )
    if let receipt = WebEidTokenSignPolicy.makeReceiptIfEligible(
      disposition: disposition,
      verifiedFreshBoundPin: outcome.verifiedEnteredPin && boundPrompt != nil,
      signingDigest: request.digest,
      signature: outcome.signature,
      certificateSHA256: token.leafCertificateSHA256
    ) {
      guard writeFreshPinReceipt(receipt) else {
        TokenLog.error("sign: failed to persist Web eID fresh-PIN receipt")
        throw TKError(.communicationError)
      }
    }
    clearPendingSign(for: token.chipSerial, disposition: disposition)
    return outcome.signature
  }

  private func executeReaderSign(
    smartCard: TKSmartCard,
    unsealingWith unsealing: CardUnsealing,
    pinPolicy: ReaderSignature.PinPolicy,
    request: SignRequest,
    token: Token
  ) throws -> ReaderSignature.Outcome {
    do {
      let outcome = try SmartCardChannel(smartCard, waits: .reader).withSession { channel in
        try ReaderSignature.perform(
          in: channel,
          unsealingWith: unsealing,
          pinPolicy: pinPolicy,
          request: request,
          token: token
        )
      }
      TokenLog.trace("sign: reader path produced \(outcome.signature.count) DER bytes")
      return outcome
    } catch let error as TokenError {
      TokenLog.error("sign: failed \(error)")
      throw error.asTKError
    } catch let error as CardOperationError {
      TokenLog.error("sign: card failed \(error)")
      throw TKError(.communicationError)
    } catch {
      TokenLog.error("sign: failed unmapped \(error)")
      throw TKError(.communicationError)
    }
  }
}
