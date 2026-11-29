// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(macOS)

  import Foundation
  import Testing

  @testable import RefineIDTestHost

  /// The Settings words are said in every language.
  @Suite
  internal struct SettingsStringsTests {
    private static var catalog: URL {
      URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Sources/App/Localizable.xcstrings")
    }

    private static func check(_ expected: [String: [String: String]]) throws {
      let data = try Data(contentsOf: Self.catalog)
      let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let strings = try #require(json["strings"] as? [String: Any])
      for (key, translations) in expected {
        let entry = try #require(strings[key] as? [String: Any])
        let localizations = try #require(entry["localizations"] as? [String: Any])
        for (language, value) in translations {
          let localization = try #require(localizations[language] as? [String: Any])
          let unit = try #require(localization["stringUnit"] as? [String: Any])
          #expect(unit["value"] as? String == value, "\(key) in \(language)")
        }
      }
    }

    /// Each Settings key carries its Finnish, Swedish, and Estonian words.
    @Test
    internal func settingsKeysAreTranslated() throws {
      try Self.check([
        "Time Stamp": ["fi": "Aikaleima", "sv": "Tidsstämpel", "et": "Ajatempel"],
        "Stamp": ["fi": "Leima", "sv": "Stämpel", "et": "Tempel"],
        "Add a stamp to the PDF file": [
          "fi": "Lisää PDF-tiedostoon leima",
          "sv": "Lägg till en stämpel i PDF-filen",
          "et": "Lisa PDF-failile tempel",
        ],
        "Qualified timestamp server": [
          "fi": "Hyväksytty aikaleimapalvelin",
          "sv": "Kvalificerad tidsstämpelserver",
          "et": "Kvalifitseeritud ajatempliserver",
        ],
        "Restore Defaults": [
          "fi": "Palauta oletukset",
          "sv": "Återställ standardvärden",
          "et": "Taasta vaikeväärtused",
        ],
        "Not a usable address": [
          "fi": "Osoite ei ole käyttökelpoinen",
          "sv": "Adressen kan inte användas",
          "et": "Aadress ei ole kasutatav",
        ],
        "Signing Service": [
          "fi": "Allekirjoituspalvelu",
          "sv": "Underskriftstjänst",
          "et": "Allkirjastamisteenus",
        ],
        "Signature Creation Service": [
          "fi": "Allekirjoituspalvelu (Signature Creation Service)",
          "sv": "Underskriftstjänst (Signature Creation Service)",
          "et": "Allkirjastamisteenus (Signature Creation Service)",
        ],
      ])
    }

    /// Each timestamp Test key carries its Finnish, Swedish, and Estonian words.
    @Test
    internal func timestampStatusKeysAreTranslated() throws {
      try Self.check([
        "Not tested": ["fi": "Ei testattu", "sv": "Ej testad", "et": "Testimata"],
        "Testing…": ["fi": "Testataan…", "sv": "Testar…", "et": "Testimine…"],
        "Verified %@": [
          "fi": "Vahvistettu %1$@", "sv": "Verifierad %1$@", "et": "Kinnitatud %1$@",
        ],
        "Failed %@": [
          "fi": "Epäonnistui %1$@", "sv": "Misslyckades %1$@", "et": "Ebaõnnestus %1$@",
        ],
        "Failed %@: %@": [
          "fi": "Epäonnistui %1$@: %2$@",
          "sv": "Misslyckades %1$@: %2$@",
          "et": "Ebaõnnestus %1$@: %2$@",
        ],
      ])
    }

    /// Each timestamp failure reason carries its Finnish, Swedish, and Estonian words.
    @Test
    internal func timestampReasonKeysAreTranslated() throws {
      try Self.check([
        "Not on the EU trusted lists": [
          "fi": "Ei EU:n luottamuslistoilla",
          "sv": "Inte på EU:s förteckning över betrodda tjänster",
          "et": "Puudub ELi usaldusnimekirjadest",
        ],
        "EU trusted lists unavailable": [
          "fi": "EU:n luottamuslistat eivät olleet saatavilla",
          "sv": "EU:s förteckningar över betrodda tjänster var inte tillgängliga",
          "et": "ELi usaldusnimekirjad ei ole saadaval",
        ],
        "Invalid timestamp response": [
          "fi": "Virheellinen aikaleimavastaus",
          "sv": "Ogiltigt tidsstämpelsvar",
          "et": "Vigane ajatemplivastus",
        ],
        "Secure random bytes unavailable": [
          "fi": "Suojattuja satunnaislukuja ei saatu",
          "sv": "Säkra slumptal kunde inte skapas",
          "et": "Turvalised juhubaidid pole saadaval",
        ],
        "Timestamp declined": [
          "fi": "Aikaleima evätty", "sv": "Tidsstämpel nekad", "et": "Ajatempel lükati tagasi",
        ],
        "Service unreachable": [
          "fi": "Palvelimeen ei saatu yhteyttä",
          "sv": "Tjänsten kunde inte nås",
          "et": "Teenus pole kättesaadav",
        ],
        "No network connection": [
          "fi": "Ei verkkoyhteyttä", "sv": "Ingen nätverksanslutning", "et": "Võrguühendus puudub",
        ],
        "Check the address and test again.": [
          "fi": "Tarkista osoite ja testaa uudelleen.",
          "sv": "Kontrollera adressen och testa igen.",
          "et": "Kontrolli aadressi ja testi uuesti.",
        ],
      ])
    }

    /// Each Settings language carries the group titles.
    ///
    /// The address field carries no title: the URL takes the whole row.
    @Test
    internal func settingsBundleTitlesAreTranslated() throws {
      let bundle = Self.catalog
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Settings.bundle")
      let expected: [String: [String: String]] = [
        "en": [
          "Qualified Time Stamping Authority": "Qualified Time Stamping Authority",
          "Card": "Card",
          "Organization Card": "Organization Card",
          "Stamp": "Stamp",
        ],
        "fi": [
          "Qualified Time Stamping Authority": "Hyväksytty aikaleimavarmentaja",
          "Card": "Kortti",
          "Organization Card": "Organisaatiokortti",
          "Stamp": "Leima",
        ],
        "sv": [
          "Qualified Time Stamping Authority": "Kvalificerad tidsstämplingsauktoritet",
          "Card": "Kort",
          "Organization Card": "Organisationskort",
          "Stamp": "Stämpel",
        ],
        "et": [
          "Qualified Time Stamping Authority": "Kvalifitseeritud ajatempliteenuse osutaja",
          "Card": "Kaart",
          "Organization Card": "Organisatsioonikaart",
          "Stamp": "Tempel",
        ],
      ]
      for (language, row) in expected {
        let data = try Data(contentsOf: bundle.appending(path: "\(language).lproj/Root.strings"))
        let table = try #require(
          PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        for (key, value) in row { #expect(table[key] == value) }
        #expect(table["Address"] == nil)
      }
    }

    /// The iOS Settings bundle edits the store's key, prefilled with the store's default.
    @Test
    internal func settingsBundleEditsTheStore() throws {
      let bundle = Self.catalog
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Settings.bundle/Root.plist")
      let data = try Data(contentsOf: bundle)
      let plist = try #require(
        PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
      let specifiers = try #require(plist["PreferenceSpecifiers"] as? [[String: Any]])
      let field = try #require(specifiers.first { $0["Type"] as? String == "PSTextFieldSpecifier" })
      #expect(specifiers.filter { $0["Type"] as? String == "PSTextFieldSpecifier" }.count == 1)
      #expect(field["Key"] as? String == TimestampAuthorityStore.key)
      #expect(field["DefaultValue"] as? String == TimestampAuthorityStore.defaultAddress)
      let orgToggles = specifiers.filter { $0["Key"] as? String == OrganizationCardStore.key }
      #if FEATURE_ORGANIZATION_CARD
        #expect(orgToggles.count == 1)
      #else
        // No build enables organization cards right now, so Settings
        // offers no switch for them; a value stored earlier stays
        // stored and gated, not deleted.
        #expect(orgToggles.isEmpty)
      #endif
      // The Settings bundle ships on iOS only, and iOS keeps the
      // visible stamp; the macOS build's flag does not govern it.
      let stampToggle = try #require(
        specifiers.first { $0["Key"] as? String == StampStore.key })
      #expect(specifiers.filter { $0["Key"] as? String == StampStore.key }.count == 1)
      #expect(stampToggle["DefaultValue"] as? Bool == false)
    }
  }

#endif
