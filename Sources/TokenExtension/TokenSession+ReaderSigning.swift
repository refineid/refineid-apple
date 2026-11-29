// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation

extension TokenSession {
  internal func storeCollectedPrompt(digits: String, operationID: UUID) {
    guard !digits.isEmpty else { return }
    promptLock.lock()
    collectedPrompt = CollectedPrompt(digits: digits, operationID: operationID)
    promptLock.unlock()
  }

  internal func cancelCollectedPrompt(operationID: UUID) {
    promptLock.lock()
    if collectedPrompt?.operationID == operationID {
      collectedPrompt = nil
    }
    promptLock.unlock()
  }

  internal func hasCollectedPrompt() -> Bool {
    promptLock.lock()
    let present = collectedPrompt != nil
    promptLock.unlock()
    return present
  }

  internal func takeCollectedPrompt() -> CollectedPrompt? {
    promptLock.lock()
    let prompt = collectedPrompt
    collectedPrompt = nil
    promptLock.unlock()
    return prompt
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

  /// The signature taken through a reader, in one exclusive session opened here.
  internal func signThroughReader(
    token: Token,
    unsealingWith unsealing: CardUnsealing,
    request: SignRequest
  ) throws -> Data {
    let leaseSnapshot = currentLeaseSnapshot(matchingDigest: request.digest)
    let matchedLease = leaseSnapshot.matchedLease
    let allowCachedPin1 = !leaseSnapshot.hasUnreadableOrActiveLease
    let entered = takeCollectedPrompt()?.digits
    if let lease = matchedLease {
      guard entered != nil else {
        throw TKError(.authenticationNeeded)
      }
      guard isLeaseStillActive(lease, matchingDigest: request.digest) else {
        throw TKError(.canceledByUser)
      }
    }
    let pinPolicy = ReaderSignature.PinPolicy(
      enteredPin: entered,
      allowCachedPin1: allowCachedPin1
    )
    let smartCard = try requestedSmartCard()
    let signature = try executeReaderSign(
      smartCard: smartCard,
      unsealingWith: unsealing,
      pinPolicy: pinPolicy,
      request: request,
      token: token
    )
    if let lease = matchedLease {
      let receipt = WebEidFreshPinReceipt(
        leaseID: lease.leaseID,
        signingDigest: request.digest,
        signature: signature,
        certificateSHA256: token.leafCertificateSHA256
      )
      guard writeFreshPinReceipt(receipt) else {
        TokenLog.error("sign: failed to persist Web eID fresh-PIN receipt")
        throw TKError(.communicationError)
      }
    }
    PendingSigningState.shared.clear(serial: token.chipSerial, leaseID: matchedLease?.leaseID)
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
