// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation

extension TokenSession {
  internal func storeCollectedPrompt(digits: String, operationID: UUID) {
    guard !digits.isEmpty else { return }
    promptLock.lock()
    collectedPrompt = CollectedPrompt(digits: digits, operationID: operationID)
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

  internal func hasReusableFieldPin(for serial: ChipSerial) -> Bool {
    let leaseSnapshot = currentLeaseSnapshot()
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
    return Pin1Memory.shared.holdsAccepted(serial: serial)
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

    case .indeterminate, .revoked:
      break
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
    let disposition = WebEidTokenSignPolicy.evaluate(snapshot: leaseSnapshot)
    if disposition == .revoked {
      throw TKError(.canceledByUser)
    }
    if case .matched = disposition, prompt == nil {
      throw TKError(.authenticationNeeded)
    }
    let pinPolicy = ReaderSignature.PinPolicy(
      enteredPin: prompt?.digits,
      allowCachedPin1: disposition.allowsCachedPin1,
      beforePinCommand: { [self] in
        if case .matched(let lease) = disposition {
          guard isLeaseStillActive(lease, matchingDigest: request.digest) else {
            throw TokenError.userCancelled
          }
        }
      }
    )
    let smartCard = try requestedSmartCard()
    let signature = try executeReaderSign(
      smartCard: smartCard,
      unsealingWith: unsealing,
      pinPolicy: pinPolicy,
      request: request,
      token: token
    )
    if let receipt = WebEidTokenSignPolicy.makeReceiptIfEligible(
      disposition: disposition,
      usedFreshPin: prompt != nil,
      signingDigest: request.digest,
      signature: signature,
      certificateSHA256: token.leafCertificateSHA256
    ) {
      guard writeFreshPinReceipt(receipt) else {
        TokenLog.error("sign: failed to persist Web eID fresh-PIN receipt")
        throw TKError(.communicationError)
      }
    }
    clearPendingSign(for: token.chipSerial, disposition: disposition)
    return signature
  }

  private func executeReaderSign(
    smartCard: TKSmartCard,
    unsealingWith unsealing: CardUnsealing,
    pinPolicy: ReaderSignature.PinPolicy,
    request: SignRequest,
    token: Token
  ) throws -> Data {
    do {
      let signature = try SmartCardChannel(smartCard, waits: .reader).withSession { channel in
        try ReaderSignature.perform(
          in: channel,
          unsealingWith: unsealing,
          pinPolicy: pinPolicy,
          request: request,
          token: token
        )
      }
      TokenLog.trace("sign: reader path produced \(signature.count) DER bytes")
      return signature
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
