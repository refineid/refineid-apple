// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Testing

@Suite(.serialized)
internal final class VirtualIDCardSigningTests {
  @Test
  internal func testQualifiedSignatureSuccessRestoresPIN2Allowance() async {
    var state = VirtualIDCard.Scenario.registeredNearField.snapshot
    state.card.pin2.attemptsRemaining = 3
    let card = VirtualIDCard(snapshot: state)

    let result = await card.authorizeQualifiedSignature(
      pin2: state.card.pin2.value)
    let latest = await card.inspect()

    expectState(result == .success, sourceLocation: #_sourceLocation)
    #expect(latest.card.pin2.attemptsRemaining == 5, sourceLocation: #_sourceLocation)
    expectState(!latest.device.pendingSigningRequest, sourceLocation: #_sourceLocation)
  }

  @Test
  internal func testInvalidSignatureEntriesNeverReachTheCard() async {
    let invalid = ["", "123", "1234567890123", "12a456"]
    for entry in invalid {
      var state = VirtualIDCard.Scenario.registeredNearField.snapshot
      state.card.pin2.attemptsRemaining = 4
      let card = VirtualIDCard(snapshot: state)

      let result = await card.authorizeQualifiedSignature(pin2: entry)
      expectState(result == .invalidEntry, sourceLocation: #_sourceLocation)
      let latest = await card.inspect()
      #expect(latest.card.pin2.attemptsRemaining == 4, sourceLocation: #_sourceLocation)
      expectState(!latest.device.pendingSigningRequest, sourceLocation: #_sourceLocation)
    }
  }

  @Test
  internal func testQualifiedSignatureNeverSpendsLastAttempt() async {
    for remaining: UInt8 in 0...RetryCount.lowAttemptCeiling {
      var state = VirtualIDCard.Scenario.registeredNearField.snapshot
      state.card.pin2.attemptsRemaining = remaining
      let card = VirtualIDCard(snapshot: state)

      let result = await card.authorizeQualifiedSignature(pin2: "000000")
      let latest = await card.inspect()

      if remaining == 0 {
        expectState(result == .blocked, sourceLocation: #_sourceLocation)
      } else {
        expectState(
          result == (.refusedLowAttempts(remaining: remaining)), sourceLocation: #_sourceLocation)
      }
      #expect(latest.card.pin2.attemptsRemaining == remaining, sourceLocation: #_sourceLocation)
    }
  }

  @Test
  internal func testWrongSignaturePINConsumesExactlyOneEligibleAttempt() async {
    for remaining: UInt8 in RetryFloor.minimumAttemptsToProceed...RetryCount.pristineAllowance {
      var state = VirtualIDCard.Scenario.registeredNearField.snapshot
      state.card.pin2.attemptsRemaining = remaining
      let card = VirtualIDCard(snapshot: state)

      let result = await card.authorizeQualifiedSignature(pin2: "000000")
      let latest = await card.inspect()

      expectState(result == (.rejected(remaining: remaining - 1)), sourceLocation: #_sourceLocation)
      #expect(
        latest.card.pin2.attemptsRemaining == (remaining - 1), sourceLocation: #_sourceLocation)
    }
  }

  @Test
  internal func testSignatureCertificateAndFaultsFailWithoutGuessing() async {
    for certificate in VirtualIDCard.CertificateState.allCases
    where certificate != .valid {
      var unavailable = VirtualIDCard.Scenario.registeredNearField.snapshot
      unavailable.card.signatureCertificate = certificate
      let card = VirtualIDCard(snapshot: unavailable)
      let result = await card.authorizeQualifiedSignature(
        pin2: unavailable.card.pin2.value)
      expectState(result == .certificateUnavailable, sourceLocation: #_sourceLocation)
      let latest = await card.inspect()
      #expect(latest.card.pin2.attemptsRemaining == 5, sourceLocation: #_sourceLocation)
      expectState(!latest.device.pendingSigningRequest, sourceLocation: #_sourceLocation)
    }

    var interrupted = VirtualIDCard.Scenario.registeredNearField.snapshot
    interrupted.faults =
      VirtualIDCard.FaultPreset.responseLostAfterSignature.faults
    let interruptedCard = VirtualIDCard(snapshot: interrupted)
    let interruptedResult = await interruptedCard.authorizeQualifiedSignature(
      pin2: interrupted.card.pin2.value)
    expectState(
      interruptedResult == (.transportFailure(.connectionLost)), sourceLocation: #_sourceLocation)
    let latest = await interruptedCard.inspect()
    #expect(latest.card.pin2.attemptsRemaining == 5, sourceLocation: #_sourceLocation)
    expectState(!latest.device.pendingSigningRequest, sourceLocation: #_sourceLocation)
  }

  @Test
  internal func testUnreachableCardsAndPreCommandFaultSpendNothing() async {
    var states: [VirtualIDCard.Snapshot] = []
    var absent = VirtualIDCard.Scenario.registeredNearField.snapshot
    absent.card.cardPresent = false
    states.append(absent)
    var readerDisconnected = VirtualIDCard.Scenario.activatedReader.snapshot
    readerDisconnected.card.readerConnected = false
    states.append(readerDisconnected)
    var commandInterrupted = VirtualIDCard.Scenario.registeredNearField.snapshot
    commandInterrupted.faults =
      VirtualIDCard.FaultPreset.cardRemovedDuringSignature.faults
    states.append(commandInterrupted)

    for state in states {
      let card = VirtualIDCard(snapshot: state)
      guard
        case .transportFailure = await card.authorizeQualifiedSignature(
          pin2: state.card.pin2.value)
      else {
        Issue.record("unreachable virtual card did not fail at its boundary")
        continue
      }
      let latest = await card.inspect()
      #expect(latest.card.pin2.attemptsRemaining == 5, sourceLocation: #_sourceLocation)
      expectState(!latest.device.pendingSigningRequest, sourceLocation: #_sourceLocation)
    }
  }

  @Test
  internal func testEstonianInitialPin2BlocksSigningUntilChangedOrReset() async {
    let card = VirtualIDCard(scenario: .estonianInitialPIN2NearField)
    let initial = await card.inspect()
    #expect(initial.card.profile == .estonian2025)
    #expect(initial.card.profile.pristineAllowance == 3)
    #expect(initial.card.pin2RequiresChangeBeforeSigning == true)

    // Signing is refused before spending an attempt while initial PIN 2 is unchanged.
    let blocked = await card.authorizeQualifiedSignature(pin2: "12345")
    #expect(blocked == .pin2ChangeRequired)
    let afterBlocked = await card.inspect()
    #expect(afterBlocked.card.pin2.attemptsRemaining == 3)

    // Changing PIN 2 accepts 5-digit Estonian PINs, clears the flag, and enables signing.
    let changed = await card.changePIN2(current: "12345", new: "54321")
    #expect(changed.outcome == .success)
    #expect(changed.snapshot.card.pin2RequiresChangeBeforeSigning == false)
    #expect(changed.snapshot.card.pin2.attemptsRemaining == 3)

    let signed = await card.authorizeQualifiedSignature(pin2: "54321")
    #expect(signed == .success)
    let afterSigned = await card.inspect()
    #expect(afterSigned.card.pin2.attemptsRemaining == 3)
  }

  @Test
  internal func testEstonianResetPin2ClearsInitialPin2AndProfileSwitchAdaptsState() async {
    let card = VirtualIDCard(scenario: .estonianInitialPIN2Reader)
    let reset = await card.resetPIN2(puk: "12345678", new: "54321")
    #expect(reset.outcome == .success)
    #expect(reset.snapshot.card.pin2RequiresChangeBeforeSigning == false)
    #expect(reset.snapshot.card.pin2.attemptsRemaining == 3)
    #expect(reset.snapshot.card.puk.attemptsRemaining == 3)

    let recoveryCard = VirtualIDCard(scenario: .estonianPIN2RecoveryReader)
    let refused = await recoveryCard.authorizeQualifiedSignature(pin2: "12345")
    #expect(refused == .refusedLowAttempts(remaining: 1))

    var state = VirtualIDCard.Scenario.activatedReader.snapshot.card
    state.pin1.attemptsRemaining = 4
    state.switchProfile(to: .estonian2025)
    #expect(state.profile == .estonian2025)
    #expect(state.pin1.attemptsRemaining == 3)
    #expect(state.pin2.attemptsRemaining == 3)
    #expect(state.puk.attemptsRemaining == 3)
    state.pin2RequiresChangeBeforeSigning = true
    state.pin2.value = "12345"

    state.switchProfile(to: .finnishCitizen)
    #expect(state.profile == .finnishCitizen)
    #expect(state.pin2RequiresChangeBeforeSigning == false)
    #expect(state.pin1.attemptsRemaining == 5)
    #expect(state.pin2.value.count >= 6)
  }
}
