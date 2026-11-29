// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Security

/// Pure, directly testable orchestrator for the iOS Safari Web eID native
/// signing ceremony: lease publication, deadline re-checking, positive
/// single-use receipt verification, cryptographic response verification, and
/// guaranteed cleanup on every exit path.
public enum WebEidNativeCeremonyRunner {
  /// Inputs for one native Web eID authentication ceremony.
  public struct Request: Sendable {
    /// Verified HTTPS relying-party origin.
    public let origin: WebEidOrigin

    /// Relying-party challenge nonce.
    public let challengeNonce: String

    /// Selected local authentication leaf certificate DER bytes.
    public let certificateDER: Data

    /// Key profile resolved from `certificateDER`.
    public let profile: CardKeyProfile

    /// Application marketing version reported in the Web eID response.
    public let appVersion: String

    /// Optional SHA-256 hash of `(requestId, origin, tabId)` enabling cross-process
    /// lease revocation if Safari delivers `cancel` to a second extension process.
    public let cancellationKeyHash: Data?

    /// Creates a native ceremony request.
    public init(
      origin: WebEidOrigin,
      challengeNonce: String,
      certificateDER: Data,
      profile: CardKeyProfile,
      appVersion: String,
      cancellationKeyHash: Data? = nil
    ) {
      self.origin = origin
      self.challengeNonce = challengeNonce
      self.certificateDER = certificateDER
      self.profile = profile
      self.appVersion = appVersion
      self.cancellationKeyHash = cancellationKeyHash
    }
  }

  /// Lifecycle hooks and dependencies injected by the Safari extension or tests.
  public struct Dependencies {
    /// Lease/receipt store shared with `RefineIDTokenExtension`.
    public let leaseStore: WebEidFreshPinLeaseStore

    /// Single-winner monotonic completion gate.
    public let gate: WebEidCompletionGate

    /// Wall-clock time source used to stamp lease expiry.
    public let now: () -> Date

    /// Invoked immediately after lease publication succeeds so cancellation or
    /// timeout can revoke the lease file while signing is in flight.
    public let onLeaseInstalled: ((UUID) -> Void)?

    /// Invoked during `defer` cleanup before the lease file is removed.
    public let onLeaseCleared: ((UUID) -> Void)?

    /// Creates a dependency bundle.
    public init(
      leaseStore: WebEidFreshPinLeaseStore,
      gate: WebEidCompletionGate,
      now: @escaping () -> Date = Date.init,
      onLeaseInstalled: ((UUID) -> Void)? = nil,
      onLeaseCleared: ((UUID) -> Void)? = nil
    ) {
      self.leaseStore = leaseStore
      self.gate = gate
      self.now = now
      self.onLeaseInstalled = onLeaseInstalled
      self.onLeaseCleared = onLeaseCleared
    }
  }

  /// Final adjudicated ceremony outcome.
  public enum Outcome: Equatable, Sendable {
    case alreadyClaimed
    case completed(WebEidResponsePayload)
    case error(code: WebEidErrorCode, message: String)
    case fallbackToApp(remainingSeconds: TimeInterval)
    case timedOut
  }

  private struct PreparedLeaseInput {
    let signedPayload: Data
    let expectedDigest: Data
    let algorithm: SecKeyAlgorithm
  }

  /// Runs one native ceremony end to end, guaranteeing lease/receipt cleanup
  /// and refusing to release any signature without a valid single-use receipt.
  public static func run(
    request: Request,
    dependencies: Dependencies,
    sign: (_ lease: WebEidFreshPinLease, _ payload: Data, _ algorithm: SecKeyAlgorithm) -> Result<
      Data, NSError
    >
  ) -> Outcome {
    guard !dependencies.gate.isFinished else { return .alreadyClaimed }
    let remaining = dependencies.gate.remainingSeconds()
    guard remaining > 0 else {
      return dependencies.gate.claimTimeout() ? .timedOut : .alreadyClaimed
    }
    guard let prepared = Self.prepareLeaseInput(for: request) else {
      return Self.adjudicateError(
        gate: dependencies.gate,
        code: .nativeFatal,
        message: "Could not prepare Web eID authentication payload"
      )
    }
    let lease = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: prepared.expectedDigest,
      expiresAt: dependencies.now().addingTimeInterval(remaining),
      cancellationKeyHash: request.cancellationKeyHash
    )
    guard dependencies.leaseStore.writeLease(lease, now: dependencies.now()) else {
      return Self.adjudicateFallback(gate: dependencies.gate)
    }
    dependencies.onLeaseInstalled?(lease.leaseID)
    defer {
      dependencies.onLeaseCleared?(lease.leaseID)
      dependencies.leaseStore.removeLease(leaseID: lease.leaseID)
      dependencies.leaseStore.removeReceipt(leaseID: lease.leaseID)
    }
    guard !dependencies.gate.isFinished, dependencies.gate.remainingSeconds() > 0 else {
      return dependencies.gate.claimTimeout() ? .timedOut : .alreadyClaimed
    }
    switch sign(lease, prepared.signedPayload, prepared.algorithm) {
    case .success(let signatureData):
      return Self.verifyAndAdjudicateSuccess(
        signatureData: signatureData,
        lease: lease,
        request: request,
        dependencies: dependencies
      )

    case .failure(let nsError):
      return Self.adjudicateFailure(nsError, gate: dependencies.gate)
    }
  }

  private static func prepareLeaseInput(for request: Request) -> PreparedLeaseInput? {
    let params = WebEidCrypto.authParameters(for: request.profile)
    guard
      let signedPayload = WebEidCrypto.authenticationSignedPayload(
        origin: request.origin,
        challengeNonce: request.challengeNonce,
        hashFunction: params.hashFunction
      ),
      let expectedDigest = WebEidCrypto.authenticationDigest(
        origin: request.origin,
        challengeNonce: request.challengeNonce,
        hashFunction: params.hashFunction
      ),
      let algorithm = WebEidCrypto.secKeyAuthenticationAlgorithm(for: params)
    else {
      return nil
    }
    return PreparedLeaseInput(
      signedPayload: signedPayload,
      expectedDigest: expectedDigest,
      algorithm: algorithm
    )
  }

  private static func verifyAndAdjudicateSuccess(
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
        now: dependencies.now()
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

  private static func adjudicateFailure(
    _ error: NSError,
    gate: WebEidCompletionGate
  ) -> Outcome {
    switch WebEidTokenErrorDisposition.classify(error) {
    case .fallbackToApp:
      return Self.adjudicateFallback(gate: gate)

    case .userCancelled:
      return Self.adjudicateError(
        gate: gate,
        code: .userCancelled,
        message: "User cancelled the Web eID request"
      )

    case .nativeFatal:
      return Self.adjudicateError(
        gate: gate,
        code: .nativeFatal,
        message: "Could not complete Web eID authentication"
      )
    }
  }

  private static func adjudicateFallback(gate: WebEidCompletionGate) -> Outcome {
    switch gate.claimIfWithinDeadline() {
    case .alreadyClaimed:
      .alreadyClaimed

    case .timedOut:
      .timedOut

    case .proceed(let remaining):
      .fallbackToApp(remainingSeconds: remaining)
    }
  }

  private static func adjudicateError(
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
