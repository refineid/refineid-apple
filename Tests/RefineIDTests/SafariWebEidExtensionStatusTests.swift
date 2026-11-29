// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import Foundation
import Testing

@testable import RefineIDTestHost

@MainActor
@Suite(.serialized, SharedDemoStateScope())
internal struct SafariWebEidExtensionStatusTests {
  private static let estonianAllowance: UInt8 = 3
  private static let settleTimeoutSeconds = 5
  private static let settlePollMilliseconds = 10

  private static func waitUntil(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(Self.settleTimeoutSeconds)
    while !condition() {
      if Task.isCancelled || ContinuousClock.now >= deadline {
        return condition()
      }
      try? await Task.sleep(for: .milliseconds(Self.settlePollMilliseconds))
    }
    return true
  }

  private static func shouldShowGuide(
    isDemoMode: Bool,
    isReady: Bool,
    isEstonianCard: Bool,
    extensionState: SafariWebEidExtensionStatus.State
  ) -> Bool {
    #if os(macOS)
      SafariWebEidExtensionStatus.shouldShowGuide(
        isDemoMode: isDemoMode,
        availability: isReady ? .ready : .noCard,
        isEstonianCard: isEstonianCard,
        extensionState: extensionState
      )
    #else
      SafariWebEidExtensionStatus.shouldShowGuide(
        isDemoMode: isDemoMode,
        hasLocalIdentity: isReady,
        isEstonianCard: isEstonianCard,
        extensionState: extensionState
      )
    #endif
  }

  @Test(.timeLimit(.minutes(1)))
  internal func liveStateQueryReturnsWithoutMainActorIsolationCrash() async {
    // Exercises the real SafariServices XPC round-trip to ensure it never
    // traps on the background XPC reply queue.
    let state = await SafariWebEidExtensionStatus.liveStateQuery()
    #expect(state == .unknown || state == .enabled || state == .disabled)
  }

  @Test
  internal func transitionsBetweenUnknownDisabledAndEnabledAndIgnoresStaleCallbacks()
    async throws
  {
    var pending: [CheckedContinuation<SafariWebEidExtensionStatus.State, Never>] = []
    defer {
      for continuation in pending {
        continuation.resume(returning: .unknown)
      }
    }
    var openedCount = 0
    let status = SafariWebEidExtensionStatus(
      queryState: {
        await withCheckedContinuation { continuation in
          pending.append(continuation)
        }
      },
      openExtensionPreferences: { openedCount += 1 }
    )

    #expect(status.state == .unknown)

    status.refresh()
    try #require(await Self.waitUntil { !pending.isEmpty })
    pending.removeFirst().resume(returning: .disabled)
    #expect(await Self.waitUntil { status.state == .disabled })

    status.refresh()
    let staleTask = status.refreshTask
    try #require(await Self.waitUntil { !pending.isEmpty })
    status.reset()
    #expect(status.state == .unknown)

    // Late completion from before reset must be ignored.
    pending.removeFirst().resume(returning: .disabled)
    await staleTask?.value
    #expect(status.state == .unknown)

    status.refresh()
    try #require(await Self.waitUntil { !pending.isEmpty })
    pending.removeFirst().resume(returning: .enabled)
    #expect(await Self.waitUntil { status.state == .enabled })

    status.refresh()
    try #require(await Self.waitUntil { !pending.isEmpty })
    pending.removeFirst().resume(returning: .unknown)
    #expect(await Self.waitUntil { status.state == .unknown })

    status.openPreferences()
    #expect(openedCount == 1)
  }

  @Test
  internal func syncRefreshesWhenEligibleAndResetsWhenIneligible() async throws {
    var pending: [CheckedContinuation<SafariWebEidExtensionStatus.State, Never>] = []
    defer {
      for continuation in pending {
        continuation.resume(returning: .unknown)
      }
    }
    let status = SafariWebEidExtensionStatus(
      queryState: {
        await withCheckedContinuation { continuation in
          pending.append(continuation)
        }
      },
      openExtensionPreferences: {
        // Unused by eligibility sync test.
      }
    )

    // Card identified before becoming ready: stays reset without querying.
    status.sync(eligible: false)
    #expect(status.refreshTask == nil)
    #expect(pending.isEmpty)
    #expect(status.state == .unknown)

    // Card becomes ready: queries Safari and surfaces disabled state.
    status.sync(eligible: true)
    try #require(await Self.waitUntil { !pending.isEmpty })
    pending.removeFirst().resume(returning: .disabled)
    #expect(await Self.waitUntil { status.state == .disabled })

    // Entering demo mode or losing readiness resets and drops stale replies.
    status.sync(eligible: true)
    let staleTask = status.refreshTask
    try #require(await Self.waitUntil { !pending.isEmpty })
    status.sync(eligible: false)
    #expect(status.state == .unknown)
    pending.removeFirst().resume(returning: .disabled)
    await staleTask?.value
    #expect(status.state == .unknown)
  }

  @Test
  internal func guideShowsOnlyForLiveReadyEstonianCardWhenExtensionIsDisabled() {
    #expect(
      Self.shouldShowGuide(
        isDemoMode: false,
        isReady: true,
        isEstonianCard: true,
        extensionState: .disabled
      )
    )
    #expect(
      !Self.shouldShowGuide(
        isDemoMode: false,
        isReady: true,
        isEstonianCard: false,
        extensionState: .disabled
      )
    )
    #expect(
      !Self.shouldShowGuide(
        isDemoMode: false,
        isReady: true,
        isEstonianCard: true,
        extensionState: .enabled
      )
    )
    #expect(
      !Self.shouldShowGuide(
        isDemoMode: false,
        isReady: true,
        isEstonianCard: true,
        extensionState: .unknown
      )
    )
    #expect(
      !Self.shouldShowGuide(
        isDemoMode: true,
        isReady: true,
        isEstonianCard: true,
        extensionState: .disabled
      )
    )
    #expect(
      !Self.shouldShowGuide(
        isDemoMode: false,
        isReady: false,
        isEstonianCard: true,
        extensionState: .disabled
      )
    )
  }

  @Test
  internal func retryHealthTracksEstonianCardFlagAndClearsItOnRemoval() throws {
    let three = try #require(RetryCount(attemptsRemaining: Self.estonianAllowance))
    let health = CredentialRetryHealth.shared
    defer { health.clear() }

    health.update(
      CredentialProbeReport(
        pin1: .remaining(three),
        pin2: .remaining(three),
        puk: .remaining(three),
        pristineAllowance: Self.estonianAllowance,
        pin2RequiresChangeBeforeSigning: false,
        isEstonianCard: true
      )
    )
    #expect(health.isEstonianCard)

    health.clear()
    #expect(!health.isEstonianCard)
  }

  #if os(macOS) || targetEnvironment(simulator)
    @Test
    internal func safariGuideStringsExistInFinnishAndSwedish() throws {
      let catalog = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Sources/App/Localizable.xcstrings")
      let json = try JSONSerialization.jsonObject(with: try Data(contentsOf: catalog))
      let strings = try #require((json as? [String: Any])?["strings"] as? [String: Any])
      let expected: [String: [String: String]] = [
        "Enable the RefineID Web eID extension in Safari to log in with an Estonian ID card.": [
          "et": "Luba Safaris laiendus RefineID Web eID, et Eesti ID-kaardiga sisse logida."
        ],
        "Open Safari Settings…": ["et": "Ava Safari seaded…"],
      ]
      for (key, expectedByLanguage) in expected {
        let entry = try #require(strings[key] as? [String: Any], "missing \(key)")
        let localizations = try #require(entry["localizations"] as? [String: Any])
        for language in ["fi", "sv", "et"] {
          let localization = try #require(localizations[language] as? [String: Any])
          let unit = try #require(localization["stringUnit"] as? [String: Any])
          let value = try #require(unit["value"] as? String)
          #expect(!value.isEmpty, "\(language) empty for \(key)")
          if let required = expectedByLanguage[language] {
            #expect(value == required, "\(language) for \(key)")
          }
        }
      }
    }
  #endif
}
