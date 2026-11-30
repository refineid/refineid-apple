// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Security

/// Verification and deadline/cancellation adjudication helpers for
/// ``WebEidNativeCeremonyRunner``.
extension WebEidNativeCeremonyRunner {
  internal static func verifyAndAdjudicateSuccess(
    signatureData: Data,
    lease: WebEidFreshPinLease,
    request: Request,
    dependencies: Dependencies
  ) -> Outcome {
    // Once `SecKeyCreateSignature` returned a signature, missing, revoked,
    // expired, or mismatched fresh-PIN confirmation is terminal (never retry
    // via app handoff after a card signature already occurred). Pre-sign
    // handoffs go to `RefineID.app`, which prompts directly for PIN 1 without
    // using `Pin1Memory`.
    guard
      let receipt = dependencies.leaseStore.takeReceipt(
        leaseID: lease.leaseID,
        now: dependencies.now
      )
    else {
      return Self.adjudicateError(
        gate: dependencies.gate,
        code: .nativeFatal,
        message: "Missing fresh PIN confirmation for Web eID authentication"
      )
    }
    guard
      receipt.matches(
        lease: lease,
        signature: signatureData,
        certificateDER: request.certificateDER
      )
    else {
      return Self.adjudicateError(
        gate: dependencies.gate,
        code: .nativeFatal,
        message: "Fresh PIN confirmation did not match this Web eID ceremony"
      )
    }
    let verification = WebEidCrypto.SecKeyAuthenticationResult(
      origin: request.origin,
      challengeNonce: request.challengeNonce,
      certificateDER: request.certificateDER,
      secKeySignature: signatureData,
      appVersion: request.appVersion
    )
    let payload = WebEidCrypto.makeVerifiedAuthenticationResponse(from: verification)
    switch dependencies.gate.claimIfWithinDeadline() {
    case .alreadyClaimed:
      return .alreadyClaimed

    case .timedOut:
      return .timedOut

    case .proceed:
      guard let payload else {
        return .error(
          code: .nativeFatal,
          message: "Authentication signature verification failed"
        )
      }
      return .completed(payload)
    }
  }

  internal static func adjudicateFailure(
    _ error: NSError,
    leaseID: UUID,
    request: Request,
    dependencies: Dependencies
  ) -> Outcome {
    switch WebEidTokenErrorDisposition.classify(error) {
    case .fallbackToApp:
      return Self.adjudicateFallback(
        gate: dependencies.gate,
        leaseID: leaseID,
        request: request,
        dependencies: dependencies
      )

    case .userCancelled:
      return Self.adjudicateError(
        gate: dependencies.gate,
        code: .userCancelled,
        message: "User cancelled the Web eID request"
      )

    case .nativeFatal:
      return Self.adjudicateError(
        gate: dependencies.gate,
        code: .nativeFatal,
        message: "Could not complete Web eID authentication"
      )
    }
  }

  internal static func adjudicateFallback(
    gate: WebEidCompletionGate,
    leaseID: UUID?,
    request: Request,
    dependencies: Dependencies
  ) -> Outcome {
    if dependencies.leaseStore.isCancelledOrRevoked(
      leaseID: leaseID,
      cancellationKeyHash: request.cancellationKeyHash,
      now: dependencies.now
    ) {
      return Self.adjudicateError(
        gate: gate,
        code: .userCancelled,
        message: "User cancelled the Web eID request"
      )
    }
    switch gate.claimIfWithinDeadline() {
    case .alreadyClaimed:
      return .alreadyClaimed

    case .timedOut:
      return .timedOut

    case .proceed(let remaining):
      return .fallbackToApp(remainingSeconds: remaining)
    }
  }

  internal static func adjudicateError(
    gate: WebEidCompletionGate,
    code: WebEidErrorCode,
    message: String
  ) -> Outcome {
    switch gate.claimIfWithinDeadline() {
    case .alreadyClaimed:
      .alreadyClaimed

    case .timedOut:
      .timedOut

    case .proceed:
      .error(code: code, message: message)
    }
  }
}
