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
/// The two transports part company at the first line of `sign`, and
/// deliberately so. The contact path is unchanged: a fresh exclusive
/// session, a retry-floor check, VERIFY PIN1 (consumed once, rejection
/// remembered), MSE:SET + PSO:CDS, and the raw card signature normalized
/// for Security.framework. The contactless path has none of that room. It runs
/// inside a field that lasts about two seconds after the mint, so it
/// takes the PIN before it touches the card at all, works in the session
/// the mint held open, reads nothing the prime already knows, and logs
/// nothing - a single diagnostic APDU there was measured costing the
/// whole handshake.
///
/// Provenance: the contactless order is the donor
/// `platform/apple/RefineIDTokenExtension/TokenSession.swift`, whose
/// transport was a Rust FFI relay; here it is CardCore's own PACE,
/// secure messaging and card operations.
internal final class TokenSession: TKSmartCardTokenSession, TKTokenSessionDelegate {
  private static let idPrefixLength = 8

  /// PIN1 collected by the most recent `beginAuth`, consumed by the next
  /// `sign` and cleared immediately after (one prompt = one signature =
  /// one PIN use).
  internal var collectedPin: String?

  /// Web eID fresh-PIN lease identifier captured when `collectedPin` was
  /// prompted, or `nil` for non-leased sessions.
  internal var collectedPinLeaseID: UUID?

  /// Identifier of the active `Pin1AuthOperation` that populated `collectedPin`.
  internal var collectedPinOperationID: UUID?

  /// PIN2 collected by a qualified `beginAuth`, consumed by the next
  /// qualified `sign` whatever its outcome: PIN 2 is asked for every
  /// signature and kept no longer (RAPP v26.11.8 §11 item 2).
  internal var collectedPin2: String?

  /// Ephemeral session identifier for logging correlation.
  internal let sessionID: String

  /// Installs this session as CryptoTokenKit's operation delegate.
  ///
  /// CryptoTokenKit dispatches key operations only through this weak
  /// delegate. Conformance alone does not install it.
  override internal init(token: TKToken) {
    let sess = "sess-" + UUID().uuidString.prefix(Self.idPrefixLength)
    self.sessionID = String(sess)
    super.init(token: token)
    delegate = self
    let tokenDesc = (token as? Token)?.tokenID ?? "unknown"
    TokenLog.info("TokenSession.init: session=\(sessionID) token=\(tokenDesc)")
  }

  /// How long something started at `instant` has taken, in milliseconds.
  private static func elapsed(since instant: ContinuousClock.Instant) -> String {
    TraceTiming.milliseconds(instant.duration(to: ContinuousClock.now))
  }

  /// The key profile behind one published object ID, or nil for a key
  /// this token did not publish.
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

    // The constraint names the credential: each published key carries
    // its own, so the qualified key can never be satisfied by a PIN1
    // flow or vice versa.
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
      // Each key names the credential it spends, and a constraint that
      // names neither must not be answered by guessing. Falling through
      // to PIN1 would collect whatever the holder typed for another
      // credential and spend PIN1's attempts on it, which is how a
      // sheet for one PIN blocks the other.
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
    #if os(iOS)
      let activeLeaseID = WebEidFreshPinLeaseStore.shared.activeLease()?.leaseID
    #else
      let activeLeaseID: UUID? = nil
    #endif
    if cardToken.interface == .fieldWithDeadline {
      return beginFieldPin1Auth(
        cardToken: cardToken,
        operation: operation,
        correlationID: correlationID,
        activeLeaseID: activeLeaseID
      )
    }

    TokenLog.notice(
      "beginAuth: op=\(operation.rawValue) correlation=\(correlationID) session=\(sessionID) - presenting PIN sheet"
    )
    return Pin1AuthOperation(correlationID: correlationID) { [weak self] pin in
      self?.collectedPin = pin
      self?.collectedPinLeaseID = activeLeaseID
    }
  }

  /// The phone's field: a value held for the card satisfies the request;
  /// otherwise the sheet stages what the holder types as the card's
  /// candidate, because the field is not open yet to verify it.
  private func beginFieldPin1Auth(
    cardToken: Token,
    operation: TKTokenOperation,
    correlationID: String,
    activeLeaseID: UUID?
  ) -> TKTokenAuthOperation {
    let serial = cardToken.chipSerial
    Pin1Memory.shared.purgeCandidates(notMatchingLeaseID: activeLeaseID)
    let hasReusablePin: Bool
    if let leaseID = activeLeaseID {
      hasReusablePin =
        PendingSigningState.shared.isPendingSign(forLeaseID: leaseID)
        && Pin1Memory.shared.holdsCandidate(serial: serial, leaseID: leaseID)
    } else {
      hasReusablePin =
        Pin1Memory.shared.holdsAccepted(serial: serial)
        || (PendingSigningState.shared.isPendingSign(forLeaseID: nil)
          && Pin1Memory.shared.holdsCandidate(serial: serial, leaseID: nil))
    }
    if hasReusablePin {
      TokenLog.info(
        "beginAuth: op=\(operation.rawValue) correlation=\(correlationID) "
          + "session=\(sessionID) - satisfied from memory"
      )
      return TKTokenAuthOperation()
    }
    TokenLog.notice(
      "beginAuth: op=\(operation.rawValue) correlation=\(correlationID) "
        + "session=\(sessionID) - presenting PIN sheet"
    )
    // Cancel activity timeout while presenting native PIN sheet so the live
    // session is retained for the signature that follows.
    cardToken.heldSession.cancelActivityTimeout()
    let operationID = UUID()
    // Capture into session-local storage first; `signInField` promotes to
    // shared `Pin1Memory` only after verifying `dataToSign` against
    // `matchedLeaseID`, so a concurrent operation's prompt can never stage
    // a candidate under another session's Web eID lease.
    return Pin1AuthOperation(
      correlationID: correlationID,
      operationID: operationID,
      capture: { [weak self] pin in
        self?.collectedPin = pin
        self?.collectedPinLeaseID = activeLeaseID
        self?.collectedPinOperationID = operationID
        TokenLog.notice("pinAuth: captured field pin correlation=\(correlationID)")
      },
      onCancel: { [weak self] cancelledOpID in
        if let self, collectedPinOperationID == cancelledOpID {
          collectedPin = nil
          collectedPinLeaseID = nil
          collectedPinOperationID = nil
        }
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

  /// The signature the system asked for, timed end to end.
  ///
  /// Entry and exit are traced here rather than in the two transport
  /// bodies below, so that every signature costs exactly two lines
  /// whichever way the card was reached, and so that the elapsed time
  /// covers the whole of what Safari waited for. The exchanges in
  /// between arrive from ``SmartCardChannel``.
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
      PendingSigningState.shared.clear()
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

  /// Routes one signature to its key, then to the transport the card
  /// was reached over.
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
    // Which interface, not which secrecy: a card on a reader's antenna
    // needs the same PACE channel as one held against a phone, but it can
    // afford everything the contact path does inside that channel --
    // reading the serial, reading the counters, and so reusing a
    // card-bound PIN instead of asking for one per signature.
    TokenLog.trace(
      "sign: interface=\(cardToken.interface) "
        + "held session=\(cardToken.heldSession.current != nil)")
    switch cardToken.interface {
    case .contact, .steadyField:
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
