// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation
import Testing

@Suite("iOS Safari Web eID configuration")
internal struct SafariWebExtensionIOSConfigurationTests {
  private static let configurationCount = 4

  private static var root: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  private static func plist(_ path: String) throws -> [String: Any] {
    let data = try Data(contentsOf: root.appending(path: path))
    return try #require(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    )
  }

  @Test("Safari Web eID extension embeds on both macOS and iOS with platform entitlements")
  internal func universalSafariExtensionProjectSettings() throws {
    let project = try String(
      contentsOf: Self.root.appending(path: "RefineID.xcodeproj/project.pbxproj"),
      encoding: .utf8
    )
    let embedLine = try #require(
      project.split(whereSeparator: \.isNewline).first { line in
        line.contains("RefineIDSafariExtension.appex in Embed Foundation Extensions")
      }
    )
    #expect(!embedLine.contains("platformFilters"))
    #expect(!embedLine.contains("platformFilter"))
    #expect(
      project.components(
        separatedBy: "CODE_SIGN_ENTITLEMENTS = \"Config/SafariExtension-iOS.entitlements\";"
      ).count - 1 == Self.configurationCount
    )
    let macOSEntitlementSetting =
      "\"CODE_SIGN_ENTITLEMENTS[sdk=macosx*]\" = Config/SafariExtension.entitlements;"
    #expect(
      project.components(separatedBy: macOSEntitlementSetting).count - 1
        == Self.configurationCount
    )
  }

  @Test("iOS Safari extension and app share only the Web eID App Group and com.apple.token access")
  internal func iosEntitlementsAndURLScheme() throws {
    let extensionEntitlements = try Self.plist("Config/SafariExtension-iOS.entitlements")
    #expect(
      Set(extensionEntitlements.keys) == [
        "com.apple.security.application-groups",
        "keychain-access-groups",
      ]
    )
    #expect(
      extensionEntitlements["com.apple.security.application-groups"] as? [String]
        == [WebEidValues.appGroupIdentifier]
    )
    #expect(
      extensionEntitlements["keychain-access-groups"] as? [String]
        == ["com.apple.token"]
    )

    let appEntitlements = try Self.plist("Config/RefineID-iOS.entitlements")
    #expect(
      appEntitlements["com.apple.security.application-groups"] as? [String]
        == [WebEidValues.appGroupIdentifier]
    )
    let keychainGroups = try #require(appEntitlements["keychain-access-groups"] as? [String])
    #expect(keychainGroups.first == "$(AppIdentifierPrefix)fi.refineid.ReFineID")

    let tokenEntitlements = try Self.plist("Config/TokenExtension-iOS.entitlements")
    #expect(
      Set(tokenEntitlements.keys) == [
        "com.apple.security.application-groups",
        "keychain-access-groups",
      ]
    )
    #expect(
      tokenEntitlements["com.apple.security.application-groups"] as? [String]
        == [WebEidValues.appGroupIdentifier]
    )
    #expect(
      tokenEntitlements["keychain-access-groups"] as? [String]
        == ["$(AppIdentifierPrefix)fi.refineid.ReFineID"]
    )

    let iosInfo = try Self.plist("Config/RefineID-iOS-Info.plist")
    let urlTypes = try #require(iosInfo["CFBundleURLTypes"] as? [[String: Any]])
    let schemes = urlTypes.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
    #expect(schemes.contains(WebEidValues.iosLaunchURLScheme))
  }

  @Test("iOS NFC discovery and select-identifiers include FINEID and Estonian pre-PACE AIDs")
  internal func iosNfcDiscoveryIncludesEstonianAndFinnishAids() throws {
    let requiredAids = [
      "A0000002471001",
      "A0000000181002030000000000000001",
      "A000000077010800070000FE00000100",
      "A000000077030C60000000FE00000500",
    ]
    let discoveryInfo = try Self.plist("Config/DiscoveryExtension-Info.plist")
    let extensionDict = try #require(discoveryInfo["NSExtension"] as? [String: Any])
    let attributes = try #require(extensionDict["NSExtensionAttributes"] as? [String: Any])
    let discoveryAids = try #require(attributes["com.apple.ctk.aid"] as? [String])
    for aid in requiredAids {
      #expect(discoveryAids.contains(aid), "DiscoveryExtension missing AID \(aid)")
    }

    let iosInfo = try Self.plist("Config/RefineID-iOS-Info.plist")
    let selectIdentifiers = try #require(
      iosInfo["com.apple.developer.nfc.readersession.iso7816.select-identifiers"] as? [String]
    )
    for aid in requiredAids {
      #expect(selectIdentifiers.contains(aid), "RefineID-iOS-Info missing select-identifier \(aid)")
    }
  }
}
