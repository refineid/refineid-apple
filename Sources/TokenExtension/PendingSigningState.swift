// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation

/// Remembers when a signing operation was requested across an NFC field renewal.
///
/// In contactless Safari authentication, certificate selection and cryptographic
/// signing occur across distinct system NFC fields. Once the user approves the
/// certificate dialog in Safari, the signature is requested against a field that
/// has expired or a card that has been moved. Marking a pending sign state tells the
/// next minted token to retain its session for signing rather than treating the
/// field as a passive certificate-discovery hold. When a Web eID fresh-PIN lease
/// is active, the pending marker is bound exclusively to that `leaseID`.
internal final class PendingSigningState: @unchecked Sendable {
  // MARK: Static Properties

  internal static let shared = PendingSigningState()
  private static let validDurationSeconds: Int = 25
  private static let validDuration: Duration = .seconds(validDurationSeconds)

  // MARK: Properties

  private let lock = NSLock()
  private var pendingSignTimestamp: ContinuousClock.Instant?
  private var pendingLeaseID: UUID?

  // MARK: Computed Properties

  /// Whether any signature request is actively pending.
  internal var isPendingSign: Bool {
    lock.lock()
    defer { lock.unlock() }
    return isLiveLocked()
  }

  // MARK: Lifecycle

  private init() {
    // Singleton instance
  }

  // MARK: Functions

  /// Whether a signature request matching `leaseID` (`nil` for non-leased mTLS)
  /// is actively pending.
  internal func isPendingSign(forLeaseID leaseID: UUID?) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard isLiveLocked() else { return false }
    return pendingLeaseID == leaseID
  }

  /// Records that a signature has been requested by the system.
  internal func recordPendingSign(leaseID: UUID?) {
    lock.lock()
    defer { lock.unlock() }
    pendingSignTimestamp = ContinuousClock.now
    pendingLeaseID = leaseID
    TokenLog.trace("field recovery: pending intent recorded leased=\(leaseID != nil)")
  }

  /// Clears any pending sign state upon signature completion or cancellation.
  internal func clear() {
    lock.lock()
    defer { lock.unlock() }
    pendingSignTimestamp = nil
    pendingLeaseID = nil
    TokenLog.trace("field recovery: pending intent cleared")
  }

  private func isLiveLocked() -> Bool {
    guard let timestamp = pendingSignTimestamp else { return false }
    if ContinuousClock.now - timestamp < Self.validDuration {
      return true
    }
    let elapsed = TraceTiming.milliseconds(timestamp.duration(to: ContinuousClock.now))
    TokenLog.trace("field recovery: pending intent expired ageMs=\(elapsed)")
    pendingSignTimestamp = nil
    pendingLeaseID = nil
    return false
  }
}
