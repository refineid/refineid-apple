// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation

/// The PIN1 prompt for a signing operation.
///
/// CryptoTokenKit presents the system numeric smart-card PIN UI and sets
/// `pin`; `finish()` captures it for the matching `sign`, which verifies
/// PIN1 and runs the signature in one card session. Leaving `apduTemplate`
/// nil keeps VERIFY and the signature in a single transport scope, so the
/// card's PIN state cannot lapse between them.
internal final class Pin1AuthOperation: TKTokenSmartCardPINAuthOperation {
  /// The constraint marker the published signing key carries for signing.
  ///
  /// CryptoTokenKit stores it against the key and hands it back in
  /// `beginAuthFor`, which is how the system knows a signature is gated
  /// behind a PIN1 prompt - without a constraint the system signs without
  /// ever asking, so Safari selects the identity but no PIN appears and
  /// the handshake fails.
  internal static let signDataConstraint = CardTokenNamespace.pin1SignDataConstraint

  private let operationID: UUID
  private let correlationID: String
  private let capture: (String) -> Void
  private let onCancel: ((UUID) -> Void)?
  private var isFinished = false

  internal convenience init(
    correlationID: String,
    capture: @escaping (String) -> Void
  ) {
    self.init(
      correlationID: correlationID,
      operationID: UUID(),
      capture: capture,
      onCancel: nil
    )
  }

  internal init(
    correlationID: String,
    operationID: UUID,
    capture: @escaping (String) -> Void,
    onCancel: ((UUID) -> Void)?
  ) {
    self.operationID = operationID
    self.correlationID = correlationID
    self.capture = capture
    self.onCancel = onCancel
    super.init()
    configureNumericPinFormat()
  }

  // CryptoTokenKit never archives a live auth operation, so decoding one
  // is unreachable; the initializer exists only for NSSecureCoding.
  internal required init?(coder: NSCoder) {
    self.operationID = UUID()
    self.correlationID = "pin-decoded"
    self.capture = { _ in
      // Unreachable: a decoded operation is never finished.
    }
    self.onCancel = nil
    super.init(coder: coder)
    configureNumericPinFormat()
  }

  override internal func finish() throws {
    defer { pin = nil }
    guard let enteredPin = pin, !enteredPin.isEmpty else {
      throw TKError(.authenticationFailed)
    }
    isFinished = true
    TokenLog.notice("pinAuth: completed correlation=\(correlationID)")
    capture(enteredPin)
  }

  private func configureNumericPinFormat() {
    pinFormat.charset = .numeric
    pinFormat.minPINLength = Pin1.minimumDigitCount
    pinFormat.maxPINLength = Pin1.maximumDigitCount
    apduTemplate = nil
  }

  deinit {
    if !isFinished {
      TokenLog.notice("pinAuth: dismissed or cancelled correlation=\(correlationID)")
      onCancel?(operationID)
    }
  }
}
