// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import RappRequester
import Testing

/// The no-card instructions say the same thing in every language: with
/// remote use off the window asks for a reader, or for the card in it; with
/// remote use on and no phone paired it asks for the phone's code.
@Suite
internal struct ReaderInstructionStringsTests {
  private static let remoteUseByLanguage: [String: [String: String]] = [
    "fi": [
      "Remote Access": "Etäkäyttö",
      "Off": "Pois",
      "On": "Päällä",
      "Phone connected": "Puhelin yhdistetty",
      "Blocked: %@": "Estetty: %@",
      "Bluetooth is off": "Bluetooth on pois päältä",
      "Bluetooth is not allowed": "Bluetoothia ei ole sallittu",
      "local network is not allowed": "lähiverkkoa ei ole sallittu",
    ],
    "sv": [
      "Remote Access": "Fjärråtkomst",
      "Off": "Av",
      "On": "På",
      "Phone connected": "Telefon ansluten",
      "Blocked: %@": "Blockerad: %@",
      "Bluetooth is off": "Bluetooth är avstängt",
      "Bluetooth is not allowed": "Bluetooth är inte tillåtet",
      "local network is not allowed": "lokalt nätverk är inte tillåtet",
    ],
    "et": [
      "Remote Access": "Kaugkasutus",
      "Off": "Väljas",
      "On": "Sees",
      "Phone connected": "Telefon ühendatud",
      "Blocked: %@": "Blokeeritud: %@",
      "Bluetooth is off": "Bluetooth on välja lülitatud",
      "Bluetooth is not allowed": "Bluetooth ei ole lubatud",
      "local network is not allowed": "kohalik võrk ei ole lubatud",
    ],
  ]

  private static var root: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  private static func catalog() throws -> [String: Any] {
    let url = root.appending(path: "Sources/App/Localizable.xcstrings")
    let data = try Data(contentsOf: url)
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(json["sourceLanguage"] as? String == "en")
    return try #require(json["strings"] as? [String: Any])
  }

  private static func value(
    for key: String, language: String, in strings: [String: Any]
  ) throws -> String {
    let entry = try #require(strings[key] as? [String: Any])
    let localizations = try #require(entry["localizations"] as? [String: Any])
    let localization = try #require(localizations[language] as? [String: Any])
    let unit = try #require(localization["stringUnit"] as? [String: Any])
    return try #require(unit["value"] as? String)
  }

  private static func expectTranslations(
    for key: String, _ expected: [String: String], in strings: [String: Any]
  ) throws {
    for (language, text) in expected {
      #expect(try Self.value(for: key, language: language, in: strings) == text)
    }
  }

  @Test
  internal func readerWithoutCardInstructionMatchesInEveryLanguage() throws {
    try Self.expectTranslations(
      for: "Insert the card into the reader.",
      [
        "fi": "Syötä kortti lukijaan.",
        "sv": "Sätt in kortet i läsaren.",
        "et": "Sisesta kaart lugejasse.",
      ],
      in: try Self.catalog()
    )
  }

  @Test
  internal func phoneReaderInstructionMatchesInEveryLanguage() throws {
    try Self.expectTranslations(
      for: "Open RefineID remote access on your phone and enter the pairing code:",
      [
        "fi": "Avaa puhelimesta RefineID etäkäyttö ja syötä yhdistämiskoodi:",
        "sv": "Öppna RefineID fjärråtkomst på telefonen och ange kopplingskoden:",
        "et": "Ava telefonis RefineID kaugkasutus ja sisesta sidumiskood:",
      ],
      in: try Self.catalog()
    )
  }

  @Test
  internal func nearFieldHoldInstructionMatchesInEveryLanguage() throws {
    try Self.expectTranslations(
      for: """
        Hold the identity card flat against the top back of the iPhone, where the \
        picture shows, and keep it still until reading finishes.
        """,
      [
        "fi": """
        Pidä henkilökortti tukevasti iPhonen takapinnan yläosaa vasten kuvan \
        osoittamassa kohdassa ja pidä se paikallaan, kunnes luku on valmis.
        """,
        "sv": """
        Håll identitetskortet plant mot övre delen av iPhones baksida där bilden \
        visar, och håll det stilla tills läsningen är klar.
        """,
        "et": """
        Hoia ID-kaarti lamedalt iPhone'i tagakülje ülaosa vastas pildil näidatud \
        kohas ja hoia seda paigal, kuni lugemine lõpeb.
        """,
      ],
      in: try Self.catalog()
    )
  }

  @Test
  internal func cardAccessNumberGuidanceInstructionMatchesInEveryLanguage() throws {
    try Self.expectTranslations(
      for:
        "The card access number (CAN) is also in the QR code, which you can read with the camera.",
      [
        "fi": "Kortin pääsykoodi (CAN) löytyy myös QR-koodista, jonka voit lukea kameralla.",
        "sv": "Kortets åtkomstkod (CAN) finns även i QR-koden som du kan läsa med kameran.",
        "et": "Kaardi juurdepääsunumber (CAN) on ka QR-koodis, mida saad lugeda kaameraga.",
      ],
      in: try Self.catalog()
    )
  }

  @Test
  internal func pairedPhoneAndPinCodesMatchInEveryLanguage() throws {
    let strings = try Self.catalog()
    let expected: [String: [String: String]] = [
      "(via phone)": [
        "fi": "(puhelimen kautta)", "sv": "(via telefonen)", "et": "(telefoni kaudu)",
      ],
      "PIN Codes": ["fi": "PIN-koodit", "sv": "PIN-koder", "et": "PIN-koodid"],
    ]
    for (key, translations) in expected {
      try Self.expectTranslations(for: key, translations, in: strings)
    }
  }

  @Test
  internal func readerRequestWithRemoteUseOffMatchesInEveryLanguage() throws {
    try Self.expectTranslations(
      for: "Turn on remote use from the top right corner.",
      [
        "fi": "Laita etäkäyttö päälle oikeasta yläreunasta.",
        "sv": "Slå på fjärråtkomst uppe till höger.",
        "et": "Lülita kaugkasutus sisse paremast ülanurgast.",
      ],
      in: try Self.catalog()
    )
  }

  @Test
  internal func remoteUseSwitchWordsMatchInEveryLanguage() throws {
    let strings = try Self.catalog()
    for (language, expected) in Self.remoteUseByLanguage {
      for (key, value) in expected {
        #expect(try Self.value(for: key, language: language, in: strings) == value)
      }
    }
  }

  @Test
  internal func phoneCardRequestsMatchInEveryLanguage() throws {
    let strings = try Self.catalog()
    try Self.expectTranslations(
      for: "Insert the card into the phone's card reader.",
      [
        "fi": "Syötä kortti puhelimen kortinlukijaan.",
        "sv": "Sätt in kortet i telefonens kortläsare.",
        "et": "Sisesta kaart telefoni kaardilugejasse.",
      ],
      in: strings
    )
    try Self.expectTranslations(
      for: "Place the card on the phone.",
      [
        "fi": "Aseta kortti puhelimeen.",
        "sv": "Lägg kortet på telefonen.",
        "et": "Aseta kaart telefonile.",
      ],
      in: strings
    )
  }

  @Test
  internal func viewsUseTheTranslatedKeys() throws {
    let identity = try String(
      contentsOf: Self.root.appending(path: "Sources/App/IdentityStateView.swift"),
      encoding: .utf8
    )
    #expect(identity.contains("Insert the card into the reader."))
    let prompt = try String(
      contentsOf: Self.root.appending(path: "Sources/App/RemotePairingPromptView.swift"),
      encoding: .utf8
    )
    #expect(
      prompt.contains("Open RefineID remote access on your phone and enter the pairing code:")
    )
    let notes = try String(
      contentsOf: Self.root.appending(path: "Sources/App/StatusView+Notes.swift"),
      encoding: .utf8
    )
    #expect(notes.contains("RemoteUseSwitch.shared.isOn"))
    #expect(!notes.contains("isReaderConnected"))
    #expect(identity.contains("Turn on remote use from the top right corner."))
    let remoteUseFiles = try ["RemoteUseState.swift", "RemoteUseBlockage+Cause.swift"].map { name in
      try String(contentsOf: Self.root.appending(path: "Sources/App/\(name)"), encoding: .utf8)
    }
    let remoteUse = remoteUseFiles.joined()
    let keys = Self.remoteUseByLanguage["fi"]?.keys ?? [:].keys
    for key in keys {
      #expect(remoteUse.contains(key.replacingOccurrences(of: "%@", with: "\\(")))
    }
    let phoneLine = try String(
      contentsOf: Self.root.appending(path: "Sources/App/PairedPhoneLine.swift"),
      encoding: .utf8
    )
    #expect(phoneLine.contains("(via phone)"))
    #expect(!phoneLine.contains("Connecting to the phone"), "no status names the phone")
    #expect(!phoneLine.contains("Button"), "the switch is the only control that forgets")
    let pinCodes = try String(
      contentsOf: Self.root.appending(path: "Sources/App/PinCodesButton.swift"),
      encoding: .utf8
    )
    #expect(pinCodes.contains("PIN Codes"))
    let request = try String(
      contentsOf: Self.root.appending(path: "Sources/App/PhoneCardRequestLine.swift"),
      encoding: .utf8
    )
    #expect(request.contains("Insert the card into the phone's card reader."))
    #expect(request.contains("Place the card on the phone."))
  }

  @Test
  internal func canGuidanceViewUsesTheTranslatedKey() throws {
    let guidance = try String(
      contentsOf: Self.root.appending(path: "Sources/App/CardAccessNumberGuidanceView.swift"),
      encoding: .utf8
    )
    #expect(
      guidance.contains(
        "The card access number (CAN) is also in the QR code, which you can read with the camera."
      )
    )
  }
}
