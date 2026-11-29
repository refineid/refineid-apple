// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation

extension TokenSession {
  /// The signature taken through a reader, in one exclusive session
  /// opened here.
  ///
  /// With a card access number the card is on the reader's antenna and
  /// the session is unsealed with PACE first; everything after that is
  /// the same flow the contact path runs, because a reader's field lasts
  /// as long as the work does.
  internal func signThroughReader(
    token: Token,
    unsealingWith unsealing: CardUnsealing,
    request: SignRequest
  ) throws -> Data {
    let pinPolicy = takeReaderPinPolicy(forDigest: request.digest)
    // getSmartCard() returns the card but not necessarily inside an open
    // session; open one explicitly (the reference does this on every sign),
    // synchronously - no Swift concurrency on the ctkd thread, which hangs.
    let smartCard = try requestedSmartCard()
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

  private func takeReaderPinPolicy(forDigest digest: Data) -> ReaderSignature.PinPolicy {
    #if os(iOS)
      let matchedLeaseID = WebEidFreshPinLeaseStore.shared
        .activeLease(matchingDigest: digest)?.leaseID
    #else
      let matchedLeaseID: UUID? = nil
    #endif
    let rawEntered = collectedPin.flatMap { $0.isEmpty ? nil : $0 }
    let rawLeaseID = collectedPinLeaseID
    collectedPin = nil
    collectedPinLeaseID = nil
    collectedPinOperationID = nil
    let entered = rawLeaseID == matchedLeaseID ? rawEntered : nil
    return ReaderSignature.PinPolicy(
      enteredPin: entered,
      allowCachedPin1: matchedLeaseID == nil
    )
  }
}
