// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Foundation
import Observation
import SafariServices
import SwiftUI

#if os(macOS)
  import AppKit
  import RappRequester
#else
  import UIKit
#endif

/// Queries whether the RefineID Safari Web eID extension is enabled and opens
/// Safari's Extensions settings directly to it when an Estonian eID card is
/// present and the extension is turned off.
///
/// Starts as `.unknown` and never prompts unless Safari explicitly reports
/// `isEnabled == false`, so test hosts, older iOS builds without extension
/// state inspection, and non-Estonian cards never show a spurious warning.
///
/// Uses the Swift `async` overload of `SFSafariExtensionManager` instead of
/// the completion-handler overload because Apple's Objective-C header marks
/// the completion block `NS_SWIFT_UI_ACTOR` even though `SafariServices`
/// invokes it on its background XPC queue, which triggers a Swift 6
/// main-actor isolation trap (`_dispatch_assert_queue_fail`).
@MainActor
@Observable
internal final class SafariWebEidExtensionStatus {
  internal typealias StateQuery = @MainActor () async -> State
  internal typealias PreferencesOpener = @MainActor () -> Void

  internal enum State: Equatable {
    case unknown
    case enabled
    case disabled
  }

  @MainActor
  internal struct Observer: ViewModifier {
    private static var didBecomeActiveNotification: Notification.Name {
      #if os(macOS)
        NSApplication.didBecomeActiveNotification
      #else
        UIApplication.didBecomeActiveNotification
      #endif
    }

    internal let eligible: Bool
    internal let status: SafariWebEidExtensionStatus

    internal func body(content: Content) -> some View {
      content
        .onAppear { status.sync(eligible: eligible) }
        .onChange(of: eligible) { _, now in status.sync(eligible: now) }
        .onReceive(NotificationCenter.default.publisher(for: Self.didBecomeActiveNotification)) {
          _ in
          status.sync(eligible: eligible)
        }
    }
  }

  /// Bundle identifier of `RefineIDSafariExtension.appex`.
  internal static let extensionBundleIdentifier = "fi.refineid.ReFineID.safari-extension"

  internal static let shared = SafariWebEidExtensionStatus()

  internal private(set) var state: State = .unknown

  @ObservationIgnored internal private(set) var refreshTask: Task<Void, Never>?
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private let queryState: StateQuery
  @ObservationIgnored private let openExtensionPreferences: PreferencesOpener

  private convenience init() {
    self.init(
      queryState: Self.liveStateQuery,
      openExtensionPreferences: Self.livePreferencesOpener
    )
  }

  internal init(
    queryState: @escaping StateQuery,
    openExtensionPreferences: @escaping PreferencesOpener
  ) {
    self.queryState = queryState
    self.openExtensionPreferences = openExtensionPreferences
  }

  #if os(macOS)
    /// Whether the current card state should query and potentially show the
    /// Safari Web eID extension guide.
    internal static func isEligible(
      isDemoMode: Bool,
      availability: IdentityAvailability,
      isEstonianCard: Bool
    ) -> Bool {
      !isDemoMode && availability == .ready && isEstonianCard
    }

    /// Whether the main window should guide the holder to enable the Safari
    /// Web eID extension.
    internal static func shouldShowGuide(
      isDemoMode: Bool,
      availability: IdentityAvailability,
      isEstonianCard: Bool,
      extensionState: State
    ) -> Bool {
      isEligible(
        isDemoMode: isDemoMode,
        availability: availability,
        isEstonianCard: isEstonianCard
      ) && extensionState == .disabled
    }
  #else
    /// Whether the current iOS card state should query and potentially show
    /// the Safari Web eID extension guide.
    internal static func isEligible(
      isDemoMode: Bool,
      hasLocalIdentity: Bool,
      isEstonianCard: Bool
    ) -> Bool {
      !isDemoMode && hasLocalIdentity && isEstonianCard
    }

    /// Whether the iOS main screen should guide the holder to enable the
    /// Safari Web eID extension.
    internal static func shouldShowGuide(
      isDemoMode: Bool,
      hasLocalIdentity: Bool,
      isEstonianCard: Bool,
      extensionState: State
    ) -> Bool {
      isEligible(
        isDemoMode: isDemoMode,
        hasLocalIdentity: hasLocalIdentity,
        isEstonianCard: isEstonianCard
      ) && extensionState == .disabled
    }
  #endif

  internal static func liveStateQuery() async -> State {
    #if os(macOS)
      do {
        let extensionState = try await SFSafariExtensionManager.stateOfSafariExtension(
          withIdentifier: extensionBundleIdentifier
        )
        return extensionState.isEnabled ? .enabled : .disabled
      } catch {
        return .unknown
      }
    #else
      if #available(iOS 26.2, *) {
        do {
          let extensionState = try await SFSafariExtensionManager.stateOfExtension(
            withIdentifier: extensionBundleIdentifier
          )
          return extensionState.isEnabled ? .enabled : .disabled
        } catch {
          return .unknown
        }
      }
      return .unknown
    #endif
  }

  private static func livePreferencesOpener() {
    #if os(macOS)
      SFSafariApplication.showPreferencesForExtension(
        withIdentifier: extensionBundleIdentifier,
        completionHandler: nil
      )
    #else
      if #available(iOS 26.2, *) {
        SFSafariSettings.openExtensionsSettings(
          forIdentifiers: [extensionBundleIdentifier],
          completionHandler: nil
        )
      } else if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url)
      }
    #endif
  }

  internal func sync(eligible: Bool) {
    if eligible {
      refresh()
    } else {
      reset()
    }
  }

  internal func refresh() {
    refreshTask?.cancel()
    generation &+= 1
    let requestGeneration = generation
    let query = queryState
    refreshTask = Task { @MainActor [weak self] in
      guard !Task.isCancelled else { return }
      let resolved = await query()
      guard let self, !Task.isCancelled, generation == requestGeneration else { return }
      state = resolved
      refreshTask = nil
    }
  }

  internal func reset() {
    refreshTask?.cancel()
    refreshTask = nil
    generation &+= 1
    state = .unknown
  }

  internal func openPreferences() {
    openExtensionPreferences()
  }
}
