// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(macOS)

  import CardCore
  import Foundation
  import Testing

  @testable import RefineIDTestHost

  /// Verifies Estonian 2025 virtual card health, PIN 2 change remediation,
  /// and signing behavior on macOS.
  extension VirtualIDCardMacOSTests {
    @Test
    @MainActor
    internal func virtualEstonianInitialPin2HealthAndRemediationFlow() async throws {
      let demo = DemoMode.shared
      demo.activate(scenario: .estonianInitialPIN2Reader)
      defer { demo.deactivate() }

      #expect(demo.state.card.profile == .estonian2025)
      #expect(demo.activationNeeds.any == false)
      #expect(CredentialRetryHealth.shared.isEstonianCard == true)
      #expect(CredentialRetryHealth.shared.pin2RequiresChangeBeforeSigning == true)

      let management = CardManagementModel(
        transport: .reader,
        activationRequired: false,
        cardAccessNumber: nil,
        activation: nil,
        activationNeeds: nil,
        pinLengths: nil
      )
      await management.refresh()
      #expect(management.pinLengths == CardPinLengths.notListed(numbering: .estonian2025))
      #expect(management.report?.isEstonianCard == true)
      #expect(management.report?.pristineAllowance == 3)
      #expect(management.report?.pin2RequiresChangeBeforeSigning == true)

      let changed = await management.changePin2(current: "12345", new: "54321")
      #expect(changed == true)
      #expect(demo.state.card.pin2RequiresChangeBeforeSigning == false)
      #expect(CredentialRetryHealth.shared.pin2RequiresChangeBeforeSigning == false)

      let signing = SignDocumentModel()
      let tempDir = FileManager.default.temporaryDirectory
      let sourceURL = tempDir.appendingPathComponent("TestEstVirtualSign-\(UUID().uuidString).pdf")
      let destURL = tempDir.appendingPathComponent("TestEstVirtualSigned-\(UUID().uuidString).pdf")
      try Data("%PDF-1.4\n% Test\n%%EOF".utf8).write(to: sourceURL)
      defer {
        try? FileManager.default.removeItem(at: sourceURL)
        try? FileManager.default.removeItem(at: destURL)
      }
      signing.accept(sourceURL)
      await signing.sign(pin2: "54321", accessNumber: "", format: .pades) { _, _ in
        SignDocumentModel.PlaceAnswer(destination: destURL, typedName: nil)
      }
      #expect(signing.failure == nil)
      #expect(signing.signedFiles == [destURL])

      for profile in VirtualIDCard.CardProfile.allCases {
        #expect(!VirtualIDCardOverlayLocalization.cardProfileName(profile).isEmpty)
      }
      for scenario in VirtualIDCard.Scenario.allCases {
        #expect(!scenario.localizedName.isEmpty)
      }
    }
  }

#endif
