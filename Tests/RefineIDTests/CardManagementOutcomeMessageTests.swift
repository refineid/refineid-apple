// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation
import Testing

@testable import RefineIDTestHost

/// What card management tells the holder after an operation: each result
/// and failure is a localized sentence, and a composed message is one
/// translated format around a translated reason.
@MainActor
@Suite(.serialized)
internal final class CardManagementOutcomeMessageTests {
  private static func model() -> CardManagementModel {
    CardManagementModel(
      transport: .reader,
      activationRequired: false,
      cardAccessNumber: nil,
      activation: nil,
      activationNeeds: nil,
      pinLengths: nil
    )
  }

  private static func assertTranslations(
    of key: String, finnish: String, swedish: String, estonian: String
  ) throws {
    let catalog = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: "Sources/App/Localizable.xcstrings")
    let json = try JSONSerialization.jsonObject(with: try Data(contentsOf: catalog))
    let strings = try #require((json as? [String: Any])?["strings"] as? [String: Any])
    let entry = try #require(strings[key] as? [String: Any])
    let localizations = try #require(entry["localizations"] as? [String: Any])
    for (language, expected) in [("fi", finnish), ("sv", swedish), ("et", estonian)] {
      let localization = try #require(localizations[language] as? [String: Any])
      let unit = try #require(localization["stringUnit"] as? [String: Any])
      #expect((unit["value"] as? String) == (expected), "\(language)")
    }
  }

  @Test
  internal func testAnActivationThatSetBothPinsSaysSo() {
    let model = Self.model()
    let report = CardMaintenance.ActivationReport(
      scheme: .activationCodeIsPuk, pin1: .success, pin2: .success)
    #expect((model.describe(report)))
    #expect(
      (model.notice)
        == (String(localized: "Card activated: Basic PIN 1 and Signature PIN 2 are set.")))
    #expect((model.failure) == nil)
  }

  @Test
  internal func testAPartialActivationWrapsTheReason() throws {
    let model = Self.model()
    let remaining = try #require(RetryCount(attemptsRemaining: 4))
    let report = CardMaintenance.ActivationReport(
      scheme: .presetActivationPin, pin1: .success, pin2: .rejected(remaining: remaining))
    #expect(!(model.describe(report)))
    let reason = CredentialOutcomeMessage.rejection(.activationPin, remaining: remaining)
    #expect(
      (model.failure)
        == (String(localized: "Basic PIN 1 was set, but Signature PIN 2 was not: \(reason)")))
  }

  @Test
  internal func testAnUnreadableCounterNamesTheEntry() {
    let message = Self.model().message(
      for: .floorRefused(.refuseUnreadable), presenting: .activationCode, spending: .puk)
    #expect(
      (message)
        == (String(
          localized: "The activation PIN retry counter could not be read; nothing was sent.")))
  }

  @Test
  internal func testAPukTheCardAnsweredBlockedIsReportedAsTheCardsAnswer() throws {
    // The floor passes a PUK at no tries left to the card; only the
    // card's own answer says the PUK is blocked, and the way back is
    // the issuer, never a claim that the PUK was unusable.
    let message = Self.model().message(for: .pinBlocked, presenting: .puk, spending: .puk)
    #expect((message) == (CredentialOutcomeMessage.blocked(.puk)))
    #expect(
      (message)
        == (String(localized: "The card answered that the PUK is blocked.")
          + "\n"
          + String(localized: "Software cannot reset a PUK; contact the card issuer.")))
    try Self.assertTranslations(
      of: "The card answered that the PUK is blocked.",
      finnish: "Kortti vastasi, että PUK on lukittu.",
      swedish: "Kortet svarade att PUK-koden är spärrad.",
      estonian: "Kaart vastas, et PUK on blokeeritud.")
    try Self.assertTranslations(
      of: "Software cannot reset a PUK; contact the card issuer.",
      finnish: "Ohjelmisto ei voi nollata PUK-koodia; ota yhteyttä kortin myöntäjään.",
      swedish: "Programvara kan inte återställa en PUK-kod; kontakta kortutfärdaren.",
      estonian: "Tarkvara ei saa PUK-i lähtestada; võta ühendust kaardi väljaandjaga.")
  }

  @Test
  internal func testActivationSuccessIsSaidInEveryLanguage() throws {
    try Self.assertTranslations(
      of: "Card activated: Basic PIN 1 and Signature PIN 2 are set.",
      finnish: "Kortti aktivoitu: perustunnusluku 1 ja allekirjoitustunnusluku 2 on asetettu.",
      swedish: "Kortet aktiverat: grund PIN 1 och signaturkod 2 har angetts.",
      estonian: "Kaart aktiveeritud: põhi-PIN 1 ja allkirja-PIN 2 on määratud.")
  }

  @Test
  internal func testActivationEntryNamesAreSaidInEveryLanguage() throws {
    try Self.assertTranslations(
      of: "The activation PIN retry counter could not be read; nothing was sent.",
      finnish: "Aktivointitunnusluvun jäljellä olevien yritysten määrää ei voitu lukea, "
        + "joten mitään ei lähetetty.",
      swedish: "Antalet återstående försök för aktiveringskoden kunde inte läsas, "
        + "så inget skickades.",
      estonian: "Aktiveerimis-PIN-i järelejäänud katsete arvu ei saanud lugeda; "
        + "midagi ei saadetud.")
  }
}
