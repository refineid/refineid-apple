// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Security

/// Pure, directly testable orchestrator for the iOS Safari Web eID native
/// signing ceremony: pre-sign certificate profile verification, lease
/// publication, deadline re-checking, positive single-use receipt verification,
/// cryptographic response verification, and terminal tombstone preservation.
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

    /// Invoked during `defer` cleanup before the lease transitions to terminal.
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

  private enum LeasePublishOutcome {
    case failed(Outcome)
    case published(WebEidFreshPinLease)
  }

  /// Runs one native ceremony end to end, guaranteeing terminal lease cleanup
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
    let lease: WebEidFreshPinLease
    switch Self.publishLease(
      prepared: prepared,
      request: request,
      dependencies: dependencies
    ) {
    case .failed(let outcome):
      return outcome

    case .published(let written):
      lease = written
    }
    dependencies.onLeaseInstalled?(lease.leaseID)
    defer {
      dependencies.onLeaseCleared?(lease.leaseID)
      dependencies.leaseStore.terminateLease(leaseID: lease.leaseID)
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
      return Self.adjudicateFailure(
        nsError,
        leaseID: lease.leaseID,
        request: request,
        dependencies: dependencies
      )
    }
  }

  private static func publishLease(
    prepared: PreparedLeaseInput,
    request: Request,
    dependencies: Dependencies
  ) -> LeasePublishOutcome {
    let remaining = dependencies.gate.remainingSeconds()
    guard remaining > 0 else {
      return .failed(dependencies.gate.claimTimeout() ? .timedOut : .alreadyClaimed)
    }
    let lease = WebEidFreshPinLease(
      leaseID: UUID(),
      signingDigest: prepared.expectedDigest,
      expiresAt: dependencies.now().addingTimeInterval(remaining),
      cancellationKeyHash: request.cancellationKeyHash
    )
    switch dependencies.leaseStore.writeLease(lease, now: dependencies.now) {
    case .cancelled:
      return .failed(
        Self.adjudicateError(
          gate: dependencies.gate,
          code: .userCancelled,
          message: "User cancelled the Web eID request"
        )
      )

    case .storageFailure:
      return .failed(
        Self.adjudicateFallback(
          gate: dependencies.gate,
          leaseID: nil,
          request: request,
          dependencies: dependencies
        )
      )

    case .written:
      return .published(lease)
    }
  }

  private static func prepareLeaseInput(for request: Request) -> PreparedLeaseInput? {
    guard
      let facts = CertificateFacts(der: request.certificateDER),
      facts.isAuthenticationLeaf,
      let secCert = SecCertificateCreateWithData(nil, request.certificateDER as CFData),
      let publicKey = SecCertificateCopyKey(secCert),
      CardKeyProfile.resolve(fromPublicKey: publicKey) == request.profile
    else {
      return nil
    }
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
}
