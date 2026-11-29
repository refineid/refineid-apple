// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

@_spi(TokenExtension) import CardCore
// swiftlint:disable:previous attributes
import CryptoTokenKit
import Foundation
import Security

/// One session against a published token.
///
/// Advertises the certificate-selected client-authentication shapes the card
/// can sign, prompts for PIN1 through the system UI, and performs a signature.
///
/// The two transports part company at `signed`: the reader path opens a fresh
/// exclusive session, probes the retry floor, runs VERIFY PIN1 + MSE:SET +
/// PSO:CDS, and normalizes the signature; the contactless path runs inside the
/// ~2-second field the mint held open, taking the PIN before touching the card
/// and issuing no diagnostic APDUs inside the field.
///
/// Provenance: contactless ordering originates from the donor
/// `platform/apple/RefineIDTokenExtension/TokenSession.swift` using CardCore's
/// native PACE, secure messaging, and card operations.
internal final class TokenSession: TKSmartCardTokenSession, TKTokenSessionDelegate {
  /// Synchronized session-local record of a PIN1 typed into this session's
  /// system sheet, bound across `beginAuth` and `finish` and consumed
  /// atomically at entry to `sign`.
  internal struct CollectedPrompt {
    internal let digits: String
    internal let operationID: UUID
    internal let binding: WebEidTokenPromptBinding
  }

  private static let idPrefixLength = 8

  internal let promptLock = NSLock()
  internal var collectedPrompt: CollectedPrompt?
  internal var didRejectFieldReuse = false

  /// PIN2 collected by a qualified `beginAuth`, consumed by the next
  /// qualified `sign` whatever its outcome (RAPP v26.11.8 §11 item 2).
  internal var collectedPin2: String?

  /// Ephemeral session identifier for logging correlation.
  internal let sessionID: String

  /// Installs this session as CryptoTokenKit's operation delegate.
  override internal init(token: TKToken) {
    let sess = "sess-" + UUID().uuidString.prefix(Self.idPrefixLength)
    self.sessionID = String(sess)
    super.init(token: token)
    delegate = self
    let tokenDesc = (token as? Token)?.tokenID ?? "unknown"
    TokenLog.info("TokenSession.init: session=\(sessionID) token=\(tokenDesc)")
  }

  private static func profile(
    for keyObjectID: TKToken.ObjectID,
    of token: Token
  ) -> CardKeyProfile? {
    if (keyObjectID as? String) == Token.signObjectID {
      return token.signKeyProfile
    }
    return token.keyProfile
  }

  internal func tokenSession(
    _: TKTokenSession,
    beginAuthFor operation: TKTokenOperation,
    constraint: Any
  ) throws -> TKTokenAuthOperation {
    guard let cardToken = token as? Token, !cardToken.isRevoked else {
      throw TKError(.tokenNotFound)
    }

    // Each published key names its own credential constraint so PIN1 and PIN2
    // prompts can never cross-spend each other's retry counters.
    switch constraint as? String {
    case Pin2AuthOperation.signDataConstraint:
      TokenLog.notice(
        "beginAuth: op=\(operation.rawValue) - presenting PIN2 sheet "
          + "session=\(UInt(bitPattern: ObjectIdentifier(self).hashValue))"
      )
      return Pin2AuthOperation { [weak self] pin in self?.collectedPin2 = pin }

    case Pin1AuthOperation.signDataConstraint:
      return beginPin1Auth(cardToken: cardToken, operation: operation)

    default:
      TokenLog.error(
        "beginAuth: op=\(operation.rawValue) - unknown constraint "
          + "\(String(describing: constraint)); refusing"
      )
      throw TKError(.authenticationFailed)
    }
  }

  private func beginPin1Auth(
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
      "beginAuth: op=\(operation.rawValue) correlation=\(correlationID) session=\(sessionID) - presenting PIN sheet"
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
    return Pin1AuthOperation(
      correlationID: correlationID,
      operationID: operationID,
      capture: { [weak self] pin in
        self?.captureFieldPrompt(
          digits: pin,
          serial: serial,
          operationID: operationID,
          beginSnapshot: beginSnapshot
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

  internal func tokenSession(
    _: TKTokenSession,
    supports operation: TKTokenOperation,
    keyObjectID: TKToken.ObjectID,
    algorithm: TKTokenKeyAlgorithm
  ) -> Bool {
    guard let token = token as? Token else {
      TokenLog.error("supports: session token is not a RefineID Token")
      return false
    }
    guard !token.isRevoked else { return false }
    guard let profile = Self.profile(for: keyObjectID, of: token) else {
      return false
    }
    let supported =
      operation == .signData
      && SigningAlgorithmResolver.advertises(algorithm, profile: profile)
    TokenLog.notice(
      "supports: op=\(operation.rawValue) algo=\(SigningAlgorithmResolver.describe(algorithm)) "
        + "profile=\(String(describing: profile)) -> \(supported ? "YES" : "NO")"
    )
    return supported
  }

  internal func tokenSession(
    _: TKTokenSession,
    sign dataToSign: Data,
    keyObjectID: TKToken.ObjectID,
    algorithm: TKTokenKeyAlgorithm
  ) throws -> Data {
    let started = ContinuousClock.now
    TokenLog.notice(
      "sign: entry session=\(sessionID) input=\(dataToSign.count)B "
        + "algo=\(SigningAlgorithmResolver.describe(algorithm))"
    )
    do {
      let signature = try signed(
        dataToSign: dataToSign,
        keyObjectID: keyObjectID,
        algorithm: algorithm
      )
      TokenLog.notice(
        "sign: exit ok session=\(sessionID) out=\(signature.count)B ms=\(Self.elapsed(since: started))"
      )
      return signature
    } catch {
      TokenLog.error(
        "sign: exit failed session=\(sessionID) \(error) ms=\(Self.elapsed(since: started))")
      #if DEBUG
        Self.reportSignFailure(error, milliseconds: Self.elapsed(since: started))
      #endif
      throw error
    }
  }

  private func signed(
    dataToSign: Data,
    keyObjectID: TKToken.ObjectID,
    algorithm: TKTokenKeyAlgorithm
  ) throws -> Data {
    guard let cardToken = token as? Token else {
      throw TKError(.badParameter)
    }
    cardToken.heldSession.cancelActivityTimeout()
    guard !cardToken.isRevoked else {
      throw TKError(.tokenNotFound)
    }
    if (keyObjectID as? String) == Token.signObjectID {
      return try qualifiedThroughReader(
        token: cardToken,
        dataToSign: dataToSign,
        algorithm: algorithm
      )
    }
    TokenLog.trace(
      "sign: interface=\(cardToken.interface) "
        + "held session=\(cardToken.heldSession.current != nil)")
    switch cardToken.interface {
    case .contact, .steadyField:
      let prompt = takeCollectedPrompt()
      guard
        let request = SigningAlgorithmResolver.resolve(
          algorithm,
          input: dataToSign,
          profile: cardToken.keyProfile
        )
      else {
        TokenLog.error("sign: no matching algorithm - returning badParameter")
        throw TKError(.badParameter)
      }
      return try signThroughReader(
        token: cardToken,
        unsealingWith: cardToken.unsealing,
        prompt: prompt,
        request: request
      )

    case .fieldWithDeadline:
      return try signInField(
        token: cardToken,
        dataToSign: dataToSign,
        algorithm: algorithm
      )
    }
  }

  deinit {
    TokenLog.info("TokenSession.deinit: session=\(sessionID)")
  }
}
