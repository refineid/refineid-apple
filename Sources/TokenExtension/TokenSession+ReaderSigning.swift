// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation

extension TokenSession {
  internal static func elapsed(since instant: ContinuousClock.Instant) -> String {
    TraceTiming.milliseconds(instant.duration(to: ContinuousClock.now))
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
    guard let epoch = token.contactlessEpoch else { return false }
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
      return Pin1Memory.shared.holdsLeasedCandidate(
        serial: serial,
        leaseID: pendingLease,
        forContactlessEpoch: epoch
      )
    }
    return Pin1Memory.shared.holdsAccepted(serial: serial, forContactlessEpoch: epoch)
      || (PendingSigningState.shared.isPendingSign(serial: serial, leaseID: nil)
        && Pin1Memory.shared.holdsUnleasedCandidate(serial: serial, forContactlessEpoch: epoch))
  }

  internal func validateContactlessCardMode(for token: Token) throws {
    #if os(iOS)
      guard
        token.unsealing.contactlessKind
          == ContactlessCardKindStore.load()
          .gated(organizationSupported: OrganizationCardSupport.isEnabled)
      else {
        #if DEBUG
          DevErrorLog.report("NFC signature refused: card mode changed", source: .tokenExtension)
        #endif
        throw TKError(.tokenNotFound)
      }
    #endif
  }

  internal func verifyLeaseStillActiveBeforeSpendingPin(
    disposition: WebEidTokenSignPolicy.Disposition,
    digest: Data,
    serial: ChipSerial
  ) throws {
    guard case .matched(let lease) = disposition else { return }
    guard isLeaseStillActive(lease, matchingDigest: digest) else {
      Pin1Memory.shared.removeLeasedCandidates(leaseIDs: [lease.leaseID])
      PendingSigningState.shared.clear(serial: serial, leaseID: lease.leaseID)
      TokenLog.notice("sign: Web eID lease revoked or expired before VERIFY - cancelling")
      throw TKError(.canceledByUser)
    }
  }

  internal func recordPendingSignForField(
    token: Token,
    disposition: WebEidTokenSignPolicy.Disposition
  ) {
    switch disposition {
    case .matched(let lease):
      PendingSigningState.shared.recordPendingSign(
        serial: token.chipSerial,
        leaseID: lease.leaseID
      )

    case .unleased:
      PendingSigningState.shared.recordPendingSign(serial: token.chipSerial, leaseID: nil)

    case .indeterminate, .terminated:
      break
    }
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
    let disposition = try requireActionableReaderDisposition(
      for: token.chipSerial,
      digest: request.digest
    )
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
        clearPendingSign(for: token.chipSerial, disposition: disposition)
        TokenLog.error("sign: failed to persist Web eID fresh-PIN receipt")
        throw TKError(.communicationError)
      }
    }
    clearPendingSign(for: token.chipSerial, disposition: disposition)
    return outcome.signature
  }

  private func requireActionableReaderDisposition(
    for serial: ChipSerial,
    digest: Data
  ) throws -> WebEidTokenSignPolicy.Disposition {
    let leaseSnapshot = currentLeaseSnapshot(matchingDigest: digest)
    Pin1Memory.shared.removeLeasedCandidates(leaseIDs: leaseSnapshot.terminatedLeaseIDs)
    PendingSigningState.shared.clear(serial: serial, leaseIDs: leaseSnapshot.terminatedLeaseIDs)
    let disposition = WebEidTokenSignPolicy.evaluate(snapshot: leaseSnapshot)
    switch disposition {
    case .terminated:
      throw TKError(.canceledByUser)

    case .indeterminate:
      TokenLog.error("sign: reader lease state indeterminate - failing closed")
      throw TKError(.communicationError)

    case .matched, .unleased:
      return disposition
    }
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
