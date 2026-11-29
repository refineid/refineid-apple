// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation

extension TokenSession {
  internal struct FieldCaptureTarget {
    internal let serial: ChipSerial
    internal let contactlessEpoch: Pin1Memory.LifecycleEpoch?
    internal let operationID: UUID
    internal let beginSnapshot: WebEidFreshPinLeaseStore.ActiveLeaseSnapshot
  }

  private static let promptExpiryQueue = DispatchQueue(
    label: "fi.refineid.token-session.prompt-expiry",
    qos: .utility
  )
  private static let minimumPromptDelaySeconds: TimeInterval = 0.005

  internal static func currentLeaseSnapshotStatic(
    matchingDigest signingDigest: Data?
  ) -> WebEidFreshPinLeaseStore.ActiveLeaseSnapshot {
    #if os(iOS)
      WebEidFreshPinLeaseStore.shared.inspectLeases(matchingDigest: signingDigest)
    #else
      .empty
    #endif
  }

  /// Captures an NFC PIN sheet result without relying on `self` surviving for
  /// unleased mTLS prompts, while keeping lease-bound Web eID prompts strictly
  /// session-local until that session proves digest ownership in `signInField`.
  internal static func captureFieldPrompt(
    session: TokenSession?,
    digits: String,
    target: FieldCaptureTarget
  ) {
    let finishSnapshot = Self.currentLeaseSnapshotStatic(matchingDigest: nil)
    Pin1Memory.shared.removeLeasedCandidates(leaseIDs: finishSnapshot.terminatedLeaseIDs)
    PendingSigningState.shared.clear(
      serial: target.serial,
      leaseIDs: finishSnapshot.terminatedLeaseIDs
    )
    let binding = WebEidTokenPromptBinding.bind(
      atBegin: target.beginSnapshot,
      atFinish: finishSnapshot
    )
    switch binding {
    case .unleased:
      guard let epoch = target.contactlessEpoch else { return }
      if Pin1Memory.shared.stageCandidate(
        digits: digits,
        serial: target.serial,
        operationID: target.operationID,
        forContactlessEpoch: epoch
      ) {
        PendingSigningState.shared.recordPendingSign(serial: target.serial, leaseID: nil)
      }

    case .lease(_, let expiresAt):
      // Keep lease-bound NFC prompts session-local until `signInField` proves
      // this exact session owns the lease's digest (prevents an unrelated NFC
      // client's sheet from authorizing a concurrent Safari ceremony).
      session?.storeCollectedPrompt(
        digits: digits,
        operationID: target.operationID,
        binding: binding,
        expiresAt: expiresAt
      )

    case .ambiguous:
      // Ambiguous prompts can never authorize card commands; drop immediately.
      break
    }
  }

  internal func beginPin1Auth(
    cardToken: Token,
    operation: TKTokenOperation
  ) -> TKTokenAuthOperation {
    let correlationID = "pin-" + UUID().uuidString.prefix(Self.idPrefixLength)
    if cardToken.interface == .fieldWithDeadline {
      return beginFieldPin1Auth(
        cardToken: cardToken,
        operation: operation,
        correlationID: correlationID
      )
    }

    TokenLog.notice(
      "beginAuth: op=\(operation.rawValue) correlation=\(correlationID) "
        + "session=\(sessionID) - presenting PIN sheet"
    )
    let beginSnapshot = currentLeaseSnapshot()
    let operationID = UUID()
    return Pin1AuthOperation(
      correlationID: correlationID,
      operationID: operationID,
      capture: { [weak self] pin in
        self?.captureReaderPrompt(
          digits: pin,
          operationID: operationID,
          beginSnapshot: beginSnapshot
        )
      },
      onCancel: { [weak self] cancelledOpID in
        self?.cancelCollectedPrompt(operationID: cancelledOpID)
      }
    )
  }

  internal func captureReaderPrompt(
    digits: String,
    operationID: UUID,
    beginSnapshot: WebEidFreshPinLeaseStore.ActiveLeaseSnapshot
  ) {
    let finishSnapshot = currentLeaseSnapshot()
    let binding = WebEidTokenPromptBinding.bind(atBegin: beginSnapshot, atFinish: finishSnapshot)
    let now = Date()
    let defaultExpiry = now.addingTimeInterval(WebEidValues.defaultUserInteractionTimeoutSeconds)
    switch binding {
    case .lease(_, let expiresAt):
      storeCollectedPrompt(
        digits: digits,
        operationID: operationID,
        binding: binding,
        expiresAt: min(expiresAt, defaultExpiry)
      )

    case .unleased:
      storeCollectedPrompt(
        digits: digits,
        operationID: operationID,
        binding: binding,
        expiresAt: defaultExpiry
      )

    case .ambiguous:
      break
    }
  }

  internal func storeCollectedPrompt(
    digits: String,
    operationID: UUID,
    binding: WebEidTokenPromptBinding,
    expiresAt: Date
  ) {
    let now = Date()
    guard !digits.isEmpty, expiresAt > now else { return }
    let maxExpiry = now.addingTimeInterval(
      WebEidValues.maximumBridgeTimeoutSeconds + WebEidValues.responseDeliveryGraceSeconds
    )
    let clampedExpiry = min(expiresAt, maxExpiry)
    promptLock.lock()
    collectedPrompt = CollectedPrompt(
      digits: digits,
      operationID: operationID,
      binding: binding,
      expiresAt: clampedExpiry
    )
    didRejectFieldReuse = false
    promptExpiryTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: Self.promptExpiryQueue)
    let delay = max(Self.minimumPromptDelaySeconds, clampedExpiry.timeIntervalSince(now))
    timer.schedule(deadline: .now() + delay)
    timer.setEventHandler { [weak self] in
      self?.cancelCollectedPrompt(operationID: operationID)
    }
    promptExpiryTimer = timer
    timer.resume()
    promptLock.unlock()
  }

  internal func cancelCollectedPrompt(operationID: UUID) {
    promptLock.lock()
    if collectedPrompt?.operationID == operationID {
      collectedPrompt = nil
      promptExpiryTimer?.cancel()
      promptExpiryTimer = nil
    }
    promptLock.unlock()
  }

  internal func cancelPromptExpiryTimer() {
    promptLock.lock()
    promptExpiryTimer?.cancel()
    promptExpiryTimer = nil
    collectedPrompt = nil
    promptLock.unlock()
  }

  internal func takeCollectedPrompt() -> CollectedPrompt? {
    promptLock.lock()
    let prompt = collectedPrompt
    collectedPrompt = nil
    promptExpiryTimer?.cancel()
    promptExpiryTimer = nil
    promptLock.unlock()
    guard let prompt, prompt.expiresAt > Date() else { return nil }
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
    Self.currentLeaseSnapshotStatic(matchingDigest: nil)
  }

  internal func currentLeaseSnapshot(
    matchingDigest signingDigest: Data?
  ) -> WebEidFreshPinLeaseStore.ActiveLeaseSnapshot {
    Self.currentLeaseSnapshotStatic(matchingDigest: signingDigest)
  }

  private func beginFieldPin1Auth(
    cardToken: Token,
    operation: TKTokenOperation,
    correlationID: String
  ) -> TKTokenAuthOperation {
    Pin1Memory.shared.purgeExpiredLeasedCandidates()
    if consumeFieldReuseRejection() {
      return presentFieldPinSheet(
        cardToken: cardToken,
        operation: operation,
        correlationID: correlationID
      )
    }
    if hasReusableFieldPin(for: cardToken) {
      TokenLog.info(
        "beginAuth: op=\(operation.rawValue) correlation=\(correlationID) "
          + "session=\(sessionID) - satisfied from memory"
      )
      return TKTokenAuthOperation()
    }
    return presentFieldPinSheet(
      cardToken: cardToken,
      operation: operation,
      correlationID: correlationID
    )
  }

  private func presentFieldPinSheet(
    cardToken: Token,
    operation: TKTokenOperation,
    correlationID: String
  ) -> TKTokenAuthOperation {
    TokenLog.notice(
      "beginAuth: op=\(operation.rawValue) correlation=\(correlationID) "
        + "session=\(sessionID) - presenting PIN sheet"
    )
    cardToken.heldSession.cancelActivityTimeout()
    let beginSnapshot = currentLeaseSnapshot()
    let operationID = UUID()
    let serial = cardToken.chipSerial
    let contactlessEpoch = cardToken.contactlessEpoch
    return Pin1AuthOperation(
      correlationID: correlationID,
      operationID: operationID,
      capture: { [weak self] pin in
        Self.captureFieldPrompt(
          session: self,
          digits: pin,
          target: FieldCaptureTarget(
            serial: serial,
            contactlessEpoch: contactlessEpoch,
            operationID: operationID,
            beginSnapshot: beginSnapshot
          )
        )
        TokenLog.notice("pinAuth: captured field pin correlation=\(correlationID)")
      },
      onCancel: { [weak self] cancelledOpID in
        self?.cancelCollectedPrompt(operationID: cancelledOpID)
        Pin1Memory.shared.cancelCandidate(operationID: cancelledOpID)
        TokenLog.notice("pinAuth: cancelled field pin correlation=\(correlationID)")
      }
    )
  }
}
