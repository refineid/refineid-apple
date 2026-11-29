// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(macOS)

  import CardCore
  import Foundation

  extension SignDocumentModel {
    /// Authorizes a simulated signature with the virtual ID card.
    ///
    /// The simulated signature carries no timestamp, so it is named by
    /// the clock.
    internal func signWithVirtualCard(
      pin2: String,
      from source: URL,
      appearance: Int
    ) async -> SignedDocument? {
      let result = await DemoMode.shared.authorizeQualifiedSignature(pin2: pin2)
      guard appearance == cardAppearance else { return nil }
      if result == .success {
        let sourceData =
          (try? Data(contentsOf: source))
          ?? Data("%PDF-1.4\n% Virtual demonstration document\n%%EOF".utf8)
        return SignedDocument(untimestamped: sourceData, clock: Date())
      }
      if let message = failureMessage(for: result) {
        fail(message: message)
      }
      return nil
    }

    private func failureMessage(for result: VirtualIDCard.SignatureResult) -> String? {
      switch result {
      case .success:
        return nil

      case .invalidEntry:
        if DemoMode.shared.state.card.profile.isEstonian {
          return signingText(
            "error.pin2FormatEstonian", "Signature PIN 2 must contain 5 to 12 digits.")
        }
        return signingText("error.pin2Format", "Signature PIN 2 must contain 6 to 12 digits.")

      case .pin2ChangeRequired:
        return String(localized: "Change PIN 2 so you can sign documents.")

      case .blocked:
        return signingText(
          "error.pin2Blocked", "Signature PIN 2 is blocked. Reset it in PIN settings.")

      case .rejected(let remaining):
        return signingText("error.pin2Incorrect", "Signature PIN 2 is incorrect.")
          + "\n"
          + String(format: String(localized: "You have %d attempts remaining."), Int(remaining))

      case .refusedLowAttempts(let remaining):
        return String(localized: "Operation refused.")
          + "\n"
          + String(format: String(localized: "You have %d attempts remaining."), Int(remaining))

      case .certificateUnavailable:
        return String(localized: "The signature certificate is unavailable.")

      case .transportFailure:
        return String(localized: "The card connection was lost.")
      }
    }

    /// A sentence from the DocumentSigning table, which the signing
    /// view and the virtual card share.
    private func signingText(
      _ key: StaticString,
      _ fallback: String.LocalizationValue
    ) -> String {
      String(localized: key, defaultValue: fallback, table: "DocumentSigning")
    }
  }

#endif
