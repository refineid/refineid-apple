// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

/// What the simulated card and its device hold: the credentials, the
/// certificates, and the snapshot that pairs them.
extension VirtualIDCard {
  /// Which national eID card profile the virtual card emulates.
  public enum CardProfile: String, CaseIterable, Sendable {
    /// Finnish citizen ID card (FINEID S1 v4.2, 5-try allowance, 6-12 digit PIN 2).
    case finnishCitizen = "finnishCitizen"
    /// Estonian 2025 ID card (Thales MultiApp v5.1, 3-try allowance, 5-12 digit PIN 2).
    case estonian2025 = "estonian2025"

    /// Credential reference numbering for this card profile.
    public var credentialNumbering: CredentialReferenceSet {
      switch self {
      case .finnishCitizen:
        .citizen

      case .estonian2025:
        .estonian2025
      }
    }

    /// Full retry allowance of untouched credentials on this card.
    public var pristineAllowance: UInt8 {
      credentialNumbering.pristineRetryAllowance
    }

    /// Accepted PIN 1, PIN 2, and PUK digit lengths for this card.
    public var pinLengths: CardPinLengths {
      CardPinLengths.notListed(numbering: credentialNumbering)
    }

    /// Whether this profile emulates an Estonian eID card.
    public var isEstonian: Bool {
      credentialNumbering.isEstonian
    }

    /// Whether this profile uses FINEID factory activation before first use.
    public var supportsFactoryActivation: Bool {
      !isEstonian
    }
  }

  /// How the simulated device reaches the card.
  public enum Transport: String, CaseIterable, Sendable {
    case nearField = "nearField"
    case reader = "reader"
  }

  /// The condition of one on-card certificate as reads report it.
  public enum CertificateState: String, CaseIterable, Sendable {
    case valid = "valid"
    case expired = "expired"
    case revoked = "revoked"
    case unreadable = "unreadable"
    case missing = "missing"
  }

  /// One PIN or PUK as stored on the simulated card.
  public struct CredentialState: Equatable, Sendable {
    /// The digits the card currently accepts.
    public var value: String
    /// Attempts left before the credential blocks.
    public var attemptsRemaining: UInt8
    /// True while the credential still holds its factory value.
    public var isFactoryValue: Bool

    /// Creates a credential with the given digits and retry allowance.
    public init(
      value: String,
      attemptsRemaining: UInt8,
      isFactoryValue: Bool = false
    ) {
      self.value = value
      self.attemptsRemaining = attemptsRemaining
      self.isFactoryValue = isFactoryValue
    }
  }

  /// The card-side state: what a physical card itself stores and reports.
  public struct CardState: Equatable, Sendable {
    /// Which national eID card profile this card emulates.
    public var profile: CardProfile
    /// The transport this card connects over.
    public var transport: Transport
    /// True when a contact reader is attached.
    public var readerConnected: Bool
    /// True while the card is present on its transport.
    public var cardPresent: Bool
    /// The activation scheme of this card, which decides what the
    /// activation entry is.
    public var activationScheme: ActivationScheme
    /// The six-digit CAN printed on the card.
    public var cardAccessNumber: String
    /// The entry the card accepts when activating factory credentials.
    public var activationEntry: String
    /// PIN 1, the authentication credential.
    public var pin1: CredentialState
    /// PIN 2, the qualified-signature credential.
    public var pin2: CredentialState
    /// The PUK that recovers blocked PINs.
    public var puk: CredentialState
    /// True when an EstEID 2025 card still holds its initial Signature PIN 2
    /// and must change it before document signing is permitted (`DF 2F == 00`).
    public var pin2RequiresChangeBeforeSigning: Bool
    /// The holder's name as printed on the card.
    public var holderName: String
    /// The identifier that names the holder in electronic services.
    public var electronicClientIdentifier: String
    /// The serial the chip reports, as the editor holds it.
    public var chipSerialText: String
    /// The condition of the authentication certificate.
    public var authenticationCertificate: CertificateState
    /// The condition of the qualified signature certificate.
    public var signatureCertificate: CertificateState

    /// The serial the chip reports, or nil when the text is not a chip
    /// serial.
    public var chipSerial: ChipSerial? {
      ChipSerial(value: chipSerialText)
    }

    /// Creates a fully specified card state.
    public init(
      transport: Transport,
      readerConnected: Bool,
      cardPresent: Bool,
      activationScheme: ActivationScheme,
      cardAccessNumber: String,
      activationEntry: String,
      pin1: CredentialState,
      pin2: CredentialState,
      puk: CredentialState,
      holderName: String,
      electronicClientIdentifier: String,
      chipSerialText: String,
      authenticationCertificate: CertificateState,
      signatureCertificate: CertificateState,
      profile: CardProfile = .finnishCitizen,
      pin2RequiresChangeBeforeSigning: Bool = false
    ) {
      self.profile = profile
      self.transport = transport
      self.readerConnected = readerConnected
      self.cardPresent = cardPresent
      self.activationScheme = activationScheme
      self.cardAccessNumber = cardAccessNumber
      self.activationEntry = activationEntry
      self.pin1 = pin1
      self.pin2 = pin2
      self.puk = puk
      self.pin2RequiresChangeBeforeSigning = pin2RequiresChangeBeforeSigning
      self.holderName = holderName
      self.electronicClientIdentifier = electronicClientIdentifier
      self.chipSerialText = chipSerialText
      self.authenticationCertificate = authenticationCertificate
      self.signatureCertificate = signatureCertificate
    }

    /// Switches the emulated card profile while adapting retry ceilings,
    /// profile-specific PIN 2 flags, and minimum PIN 2 digit length.
    public mutating func switchProfile(to newProfile: CardProfile) {
      guard newProfile != profile else { return }
      let previousAllowance = profile.pristineAllowance
      let nextAllowance = newProfile.pristineAllowance
      profile = newProfile

      func adapt(_ credential: inout CredentialState) {
        if credential.attemptsRemaining == previousAllowance {
          credential.attemptsRemaining = nextAllowance
        } else {
          credential.attemptsRemaining = min(credential.attemptsRemaining, nextAllowance)
        }
      }
      adapt(&pin1)
      adapt(&pin2)
      adapt(&puk)

      if newProfile.isEstonian {
        pin1.isFactoryValue = false
        pin2.isFactoryValue = false
        if pin2.value.count < EstonianEidValues.pin2MinimumDigitCount {
          pin2.value = "12345"
        }
      } else {
        pin2RequiresChangeBeforeSigning = false
        if pin2.value.count < CardPinLengths.fineidPin2MinimumDigitCount {
          pin2.value = "123456"
        }
      }
    }
  }

  /// What the simulated device remembers independently of the card.
  public struct DeviceState: Equatable, Sendable {
    /// The CAN saved on the device for future near-field connections.
    public var storedCardAccessNumber: String?
    /// The CAN in use on the currently open near-field connection.
    public var connectedCardAccessNumber: String?
    /// True once the device has cached the holder's identity.
    public var cachedIdentity: Bool
    /// True once the device has published the card as a token.
    public var tokenRegistered: Bool
    /// True while a signature authorization is in flight.
    public var pendingSigningRequest: Bool

    /// Creates device state; every field defaults to a fresh device.
    public init(
      storedCardAccessNumber: String? = nil,
      connectedCardAccessNumber: String? = nil,
      cachedIdentity: Bool = false,
      tokenRegistered: Bool = false,
      pendingSigningRequest: Bool = false
    ) {
      self.storedCardAccessNumber = storedCardAccessNumber
      self.connectedCardAccessNumber = connectedCardAccessNumber
      self.cachedIdentity = cachedIdentity
      self.tokenRegistered = tokenRegistered
      self.pendingSigningRequest = pendingSigningRequest
    }
  }

  /// One observable moment: card state, device state, and queued faults.
  public struct Snapshot: Equatable, Sendable {
    /// The card-side state.
    public var card: CardState
    /// The device-side state.
    public var device: DeviceState
    /// Transport faults waiting to fire, in queue order.
    public var faults: [Fault]

    /// Creates a snapshot, with no faults queued by default.
    public init(
      card: CardState,
      device: DeviceState,
      faults: [Fault] = []
    ) {
      self.card = card
      self.device = device
      self.faults = faults
    }
  }
}
