// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import CryptoTokenKit
import Foundation

/// CryptoTokenKit entry point. `com.apple.ctk.driver-class` in
/// Config/TokenExtension-Info.plist names this class; the system
/// instantiates it when a smart card is inserted and asks the delegate to
/// create a token.
///
/// The two transports are minted differently, and the slot name is the
/// only thing there is to tell them apart before any card I/O. A contact
/// slot is read: the token reads the card's authentication certificate
/// and publishes the identity. A contactless slot is NOT read - it is
/// materialized from what the app stored while priming the card, because
/// that interface answers nothing before PACE and the system owns the
/// slot for barely two seconds. A card without the FINEID application,
/// without a readable auth certificate, without a prime, or with an
/// unsupported key profile is refused with a typed error - refusal is
/// safe: the system treats the card as not handled by this driver.
///
/// Provenance: the slot classification and the primed mint are the donor
/// `platform/apple/RefineIDTokenExtension/TokenDriver.swift`, whose
/// contactless branch was proven on device.
internal final class TokenDriver: TKSmartCardTokenDriver, TKSmartCardTokenDriverDelegate {
  /// The prime a field mint publishes from.
  private enum FieldPrime {
    /// A personal card's, with its card access number.
    case personal(PrimeStore.ContactlessMatch)

    /// An organization card's, with no password: each signature opens
    /// the card with the PIN it spends.
    case organization(OrganizationPrime, isRegistrationField: Bool)

    var chipSerial: ChipSerial {
      switch self {
      case .personal(let match):
        match.identity.chipSerial

      case .organization(let prime, _):
        prime.chipSerial
      }
    }

    var isRegistrationField: Bool {
      switch self {
      case .personal(let match):
        match.isRegistrationField

      case .organization(_, let isRegistrationField):
        isRegistrationField
      }
    }
  }

  /// How many times the mint looks for a prime before giving up.
  private static let primeWaitAttempts = 48

  /// How long the mint waits between looks for a prime.
  private static let primeWaitInterval: TimeInterval = 0.25

  /// How long to wait before the one retry a lost link earns.
  private static let retryInterval: TimeInterval = 0.15

  override internal init() {
    super.init()
    delegate = self
  }

  /// Reads the prime, allowing briefly for one being written right now.
  ///
  /// The first hold of a new card is a race the mint would otherwise
  /// always lose. The prime now happens in the SAME field as the mint:
  /// `ctkd` asks for a token the moment the card enters the slot, while
  /// the app is still running PACE and reading the certificate that
  /// becomes the prime -- so the first lookup finds nothing, and on a
  /// plain miss nothing ever asks again, leaving no token to register.
  ///
  /// Waiting converts that race into a hit. The wait is a deadline,
  /// not a delay on the happy path: an already-primed card hits on the
  /// first look and waits not at all, and a new prime returns the instant
  /// the foreground hold writes it to the store. The twelve-second
  /// ceiling accommodates cards where PACE key agreement and chunked
  /// certificate reads take several seconds over NFC (such as ECC citizen
  /// cards on Thales MultiApp v5), while still ensuring an unprimed card
  /// eventually fails rather than holding the field indefinitely.
  ///
  /// A personal card's prime is found by the whole answer to reset; an
  /// organization card's, which the phone's setup or a contact read left,
  /// by the card model's historical bytes (``OrganizationPrimeStore``).
  private static func awaitPrime(
    lookupID: PrimeLookupIdentifier,
    answerToReset: Data
  ) -> FieldPrime? {
    for attempt in 1...primeWaitAttempts {
      #if os(iOS)
        let found = ContactlessCardKindStore.load()
          .gated(organizationSupported: OrganizationCardSupport.isEnabled)
          .select(
            personal: { PrimeStore.readContactless(lookupID: lookupID).map(FieldPrime.personal) },
            organization: {
              OrganizationPrimeStore.read(answerToReset: answerToReset).map { prime in
                FieldPrime.organization(
                  prime, isRegistrationField: PrimeStore.isRegistrationFieldMarked)
              }
            })
      #else
        let organizationPrime: FieldPrime? =
          OrganizationCardSupport.isEnabled
          ? OrganizationPrimeStore.read(answerToReset: answerToReset).map { prime in
            .organization(prime, isRegistrationField: PrimeStore.isRegistrationFieldMarked)
          } : nil
        let found: FieldPrime? =
          PrimeStore.readContactless(lookupID: lookupID).map(FieldPrime.personal)
          ?? organizationPrime
      #endif
      if let found {
        if attempt > 1 {
          TokenLog.trace("mintFromPrime: prime arrived on attempt \(attempt)")
        }
        return found
      }
      Thread.sleep(forTimeInterval: primeWaitInterval)
    }
    return nil
  }

  /// Mints from the card in the reader, once more if the first attempt
  /// died on the link rather than on the card's answer.
  ///
  /// A refused command is the card speaking and is reported as itself.
  /// A session the system refused to open, an exchange left unanswered,
  /// or a link that dropped part way, is not: the system asks for a token
  /// exactly once per insertion, so a lost attempt leaves no identity
  /// published and the holder with a card that does nothing until they
  /// pull it out and push it back in. One short retry turns that into a
  /// slower mint.
  ///
  /// A wait for a session that another client kept, or that ended because
  /// the card left, earns no retry: while this mint waits, the system
  /// mints no other card for this driver, so a second wait would hold up
  /// every card inserted meanwhile for nothing.
  private static func readerToken(
    smartCard: TKSmartCard,
    aid: Data?,
    tokenDriver: TKSmartCardTokenDriver
  ) throws -> TKSmartCardToken {
    do {
      return try readerTokenOnce(smartCard: smartCard, aid: aid, tokenDriver: tokenDriver)
    } catch let failure where isTransport(failure) && smartCard.isValid {
      TokenLog.info("createToken: transport failed (\(failure)); one retry")
      Thread.sleep(forTimeInterval: retryInterval)
      return try readerTokenOnce(smartCard: smartCard, aid: aid, tokenDriver: tokenDriver)
    }
  }

  /// Converts the card's semantic activation result into an empty
  /// token.
  ///
  /// Transport failures still escape so the existing retry and
  /// CryptoTokenKit recovery paths retain their meaning.
  private static func readerTokenOnce(
    smartCard: TKSmartCard,
    aid: Data?,
    tokenDriver: TKSmartCardTokenDriver
  ) throws -> TKSmartCardToken {
    do {
      return try Token(smartCard: smartCard, aid: aid, tokenDriver: tokenDriver)
    } catch TokenError.activationRequired {
      TokenLog.notice("createToken: publishing activation-required state")
      return ActivationRequiredToken(
        smartCard: smartCard,
        aid: aid,
        tokenDriver: tokenDriver
      )
    }
  }

  /// Whether a failure is the link rather than the card's answer.
  private static func isTransport(_ failure: any Error) -> Bool {
    if case CardOperationError.exchangeUnanswered = failure { return true }
    let error = failure as NSError
    guard error.domain == TKErrorDomain else { return false }
    return error.code == TKError.Code.communicationError.rawValue
      || error.code == TKError.Code.tokenNotFound.rawValue
  }

  /// How long something started at `instant` has taken, in milliseconds.
  private static func elapsed(since instant: ContinuousClock.Instant) -> String {
    TraceTiming.milliseconds(instant.duration(to: ContinuousClock.now))
  }

  internal func tokenDriver(
    _ driver: TKSmartCardTokenDriver,
    createTokenFor smartCard: TKSmartCard,
    aid: Data?
  ) throws -> TKSmartCardToken {
    // CryptoTokenKit does not name the client. Mail listing identities
    // and Safari signing both arrive here the same way. A registered
    // contactless token is minted by opening the NFC slot, which is
    // the Ready to Scan sheet; this callback cannot refuse Mail.
    // The slot name is all there is to classify by before any card I/O.
    let transport = CardTransport.transport(forSlotNamed: smartCard.slot.name)
    let started = ContinuousClock.now
    TokenLog.info("createToken called: aid=\(aid?.count ?? -1) B via \(transport.rawValue)")
    do {
      // Transport selection is automatic. CryptoTokenKit calls this
      // driver only for a slot that exists, so an attached reader or the
      // phone's active NFC slot is, by definition, available for use.
      let token: TKSmartCardToken =
        switch transport {
        case .nearField:
          try mintFromPrime(smartCard: smartCard, aid: aid, tokenDriver: driver)

        case .reader:
          try Self.readerToken(smartCard: smartCard, aid: aid, tokenDriver: driver)
        }
      TokenLog.info(
        "createToken succeeded ms=\(Self.elapsed(since: started))"
      )
      return token
    } catch let error as TokenError {
      TokenLog.error(
        "createToken failed (TokenError): \(error) ms=\(Self.elapsed(since: started))"
      )
      throw error.asTKError
    } catch {
      TokenLog.error(
        "createToken failed (other): \(error) ms=\(Self.elapsed(since: started))"
      )
      throw error
    }
  }

  /// Materializes the contactless token from the prime store without
  /// touching the card.
  ///
  /// Both halves were bought with measured failures. The mint does NO
  /// card I/O: the system owns this slot, and a read here disrupts the
  /// session it manages - the slot goes missing about a second later and
  /// the identity never reaches Safari. The one-time registration field
  /// publishes metadata and deliberately does not take a card session.
  /// A later signing field takes the session at the end: the minting slot
  /// ends about two seconds from there, and a `beginSession` issued when
  /// the signature arrives fails with `TKError -7`.
  ///
  /// The card is live in the slot for all of this, which is the app's
  /// side of the contract: `registerSmartCard` accepts only a token
  /// created for a live slot, so a field to hold is exactly what this
  /// path can assume.
  private func mintFromPrime(
    smartCard: TKSmartCard,
    aid: Data?,
    tokenDriver: TKSmartCardTokenDriver
  ) throws -> Token {
    // Each of the three is a different fault wearing the same error, and
    // the difference is the whole diagnosis: no ATR means the slot never
    // identified a card, no identifier means the ATR was empty, and no
    // prime means this card family has no active prime on this device.
    guard let answerToReset = smartCard.slot.atr?.bytes else {
      TokenLog.error("mintFromPrime: slot reports no answer to reset")
      throw TokenError.primeMissing
    }
    guard let lookupID = PrimeLookupIdentifier(answerToReset: answerToReset) else {
      TokenLog.error("mintFromPrime: atr=\(answerToReset.count)B names no card")
      throw TokenError.primeMissing
    }
    guard let match = Self.awaitPrime(lookupID: lookupID, answerToReset: answerToReset) else {
      #if DEBUG
        DevErrorLog.report(
          "field mint: no personal or organization prime for this card", source: .tokenExtension)
      #endif
      TokenLog.error(
        "mintFromPrime: prime MISS for \(lookupID.value), "
          + "\(PrimeStore.storedCount()) prime(s) stored"
      )
      throw TokenError.primeMissing
    }
    let material = try validatedPrimedMaterial(from: match)
    // Recorded rather than written: this is inside the two seconds the
    // system gives the mint, and the line is written out by whichever
    // `createToken` outcome line follows it.
    TokenLog.trace(
      "mintFromPrime: prime HIT "
        + "leaf=\(material.identity.leafDER.count)B "
        + "issuer=\(material.identity.issuerDER?.count ?? -1)B "
        + "registration=\(match.isRegistrationField)"
    )
    let fieldPlan = resolveFieldPlan(for: match)
    TokenLog.trace(
      "mintFromPrime: signing field needed=\(fieldPlan.shouldHoldSession) "
        + "(pendingSign=\(fieldPlan.isPendingSign))"
    )
    return try Token(
      primedSmartCard: smartCard,
      aid: aid,
      tokenDriver: tokenDriver,
      material: material,
      fieldPlan: fieldPlan
    )
  }

  private func resolveFieldPlan(for match: FieldPrime) -> Token.FieldMintPlan {
    let leaseSnapshot = activeLeaseSnapshot()
    Pin1Memory.shared.removeLeasedCandidates(leaseIDs: leaseSnapshot.terminatedLeaseIDs)
    PendingSigningState.shared.clear(
      serial: match.chipSerial,
      leaseIDs: leaseSnapshot.terminatedLeaseIDs
    )
    let contactlessEpoch = Pin1Memory.shared.recordContactlessAcquisition(serial: match.chipSerial)
    let isPendingSign = PendingSigningState.shared.hasPendingSign(
      for: match.chipSerial,
      activeLeaseIDs: leaseSnapshot.activeLeaseIDs,
      allowUnleased: !leaseSnapshot.suppressesCachedPin1
    )
    let needsSigningField = resolveSigningNeed(
      serial: match.chipSerial,
      contactlessEpoch: contactlessEpoch,
      isRegistrationField: match.isRegistrationField,
      isPendingSign: isPendingSign,
      suppressCachedPin: leaseSnapshot.suppressesCachedPin1
    )
    return Token.FieldMintPlan(
      shouldHoldSession: needsSigningField,
      isPendingSign: isPendingSign,
      contactlessEpoch: contactlessEpoch
    )
  }

  private func validatedPrimedMaterial(
    from match: FieldPrime
  ) throws -> PrimedTokenMaterial {
    switch match {
    case .personal(let personal):
      try Token.validated(primed: personal.identity, chipSerial: match.chipSerial)

    case .organization(let prime, _):
      try Token.validated(organization: prime)
    }
  }

  private func activeLeaseSnapshot() -> WebEidFreshPinLeaseStore.ActiveLeaseSnapshot {
    #if os(iOS)
      WebEidFreshPinLeaseStore.shared.inspectLeases()
    #else
      .empty
    #endif
  }

  private func resolveSigningNeed(
    serial: ChipSerial,
    contactlessEpoch: Pin1Memory.LifecycleEpoch,
    isRegistrationField: Bool,
    isPendingSign: Bool,
    suppressCachedPin: Bool
  ) -> Bool {
    // A field is held for signing only once PIN1 is in memory for this
    // card (outside any active or unreadable Web eID fresh-PIN lease), or a
    // signature waits for the next field; a registration field stays the app's.
    let pinAvailable =
      !suppressCachedPin
      && Pin1Memory.shared.holdsAccepted(serial: serial, forContactlessEpoch: contactlessEpoch)
    return isPendingSign || (!isRegistrationField && pinAvailable)
  }
}
