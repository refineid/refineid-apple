// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CardCore
import SwiftUI

#if os(macOS)
  import AppKit
#endif

/// Application entry point: one small status surface on every platform.
#if !os(macOS)
  @main
#endif
internal struct RefineIDApp: App {
  #if os(macOS) && FEATURE_CONTACTLESS
    /// Keeps the quit-time observer alive for the process's lifetime.
    ///
    /// Registration hands an observer back, and it is never removed:
    /// quitting is the moment it exists for.
    @MainActor
    private enum QuitWithdrawal {
      static var observer: NSObjectProtocol?
    }
  #endif

  #if os(macOS)
    /// The status window's opening size.
    ///
    /// Content sizing keeps it fitted afterwards; this only stops the
    /// pairing invitation's one long line from deciding the width.
    private enum StatusLayout {
      static let windowWidth: CGFloat = 560
      static let windowHeight: CGFloat = 400
      static let overlayPadding: CGFloat = 20
      static let editorWidth: CGFloat = 580
      static let editorHeight: CGFloat = 640
    }
  #endif

  #if os(macOS)
    /// Whether this process only hosts the unit tests.
    ///
    /// XCTest injected its bundle and no UI test drives the app; such a run
    /// opens no window and never takes focus or a place in the Dock.
    internal static let hostsUnitTests =
      ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
      && !ProcessInfo.processInfo.arguments.contains("--ui-test")

    /// The status window's scene identifier, which AppKit also carries
    /// as the window's identifier.
    internal static let statusWindowID = "status"

    /// Title drawn in the macOS main window title bar.
    internal static var statusWindowTitle: String {
      #if DEBUG
        if !ProcessInfo.processInfo.arguments.contains("--hide-diagnostics"),
          let version = BundledVersions.read(from: .main).applicationWithSource
        {
          return "RefineID - \(version)"
        }
      #endif
      return "RefineID"
    }
  #endif

  #if os(iOS)
    /// Catches the Home Screen action that starts a demonstration.
    ///
    /// The app has no other use for an application delegate; this one
    /// exists to be where a quick action arrives. What is done with it is
    /// in ``DemoModeShortcut``.
    @UIApplicationDelegateAdaptor(DemoModeAppDelegate.self)
    private var demoModeDelegate
  #endif

  #if os(macOS)
    /// Keeps the app running after its window closes, and windowless at
    /// a login launch; ``MacAppDelegate`` says why.
    @NSApplicationDelegateAdaptor(MacAppDelegate.self)
    private var macAppDelegate
  #endif

  @ObservedObject private var demoMode = DemoMode.shared
  @State private var showsVirtualCardEditor = false

  private var demoModeBinding: Binding<Bool> {
    Binding(
      get: { demoMode.isActive },
      set: { active in
        if active {
          demoMode.activate(scenario: DemoMode.defaultScenario)
        } else {
          demoMode.deactivate()
        }
      }
    )
  }

  internal var body: some Scene {
    #if os(macOS)
      Window(Self.statusWindowTitle, id: Self.statusWindowID) {
        rootContent
          .windowFullScreenBehavior(.disabled)
      }
      .defaultSize(width: StatusLayout.windowWidth, height: StatusLayout.windowHeight)
      .windowResizability(.contentSize)
      .defaultLaunchBehavior(WebEidCoordinator.suppressesStatusWindow ? .suppressed : .presented)
      // No help book ships, so the Help menu it would open does not
      // belong. Replacing the group with nothing leaves the menu with
      // no item, and MainMenuPruner removes the empty shell. About is
      // kept and given the site under the version and copyright.
      .commands {
        CommandGroup(replacing: .appInfo) {
          Button("About RefineID") {
            ProductSite.presentAboutPanel()
          }
        }
        CommandGroup(after: .toolbar) {
          Toggle(String(localized: "Demo Mode"), isOn: demoModeBinding)
            .keyboardShortcut("d", modifiers: [.command, .option])
          if demoMode.isActive {
            Button(String(localized: "Edit Virtual Card…")) {
              demoMode.setEditorPresented(true)
            }
            .keyboardShortcut("e", modifiers: [.command, .option])
          }
        }
        CommandGroup(replacing: .help) {
          // Intentionally empty: no help item, so no Help menu.
        }
        #if DEBUG
          CommandGroup(before: .windowList) {
            if DevErrorModel.isEnabled {
              Button {
                DevErrorWindow.shared.show()
              } label: {
                Text(verbatim: "Errors")
              }
            }
          }
        #endif
      }

      PinCodesWindow()

      #if FEATURE_SCS || FEATURE_TIMESTAMP_CONFIG || FEATURE_PDF_STAMP
        Settings {
          RefineIDSettingsView()
            .writingToolsBehavior(.disabled)
            .windowFullScreenBehavior(.disabled)
        }
        .windowResizability(.contentSize)
      #endif

      // Development builds only: the release configurations exclude the
      // diagnostics sources at file level, so the scene must not exist
      // there either.
      #if DEBUG
        Window("Diagnostics", id: "diagnostics") {
          NavigationStack {
            DiagnosticsView()
          }
          .windowFullScreenBehavior(.disabled)
        }
        .windowResizability(.contentSize)
      #endif
    #else
      WindowGroup {
        rootContent
      }
    #endif
  }

  /// What the window holds.
  ///
  /// A debug build launched with a scene-bound debug mode roots the window
  /// in that mode's runner instead of the app: the mode needs a foreground
  /// window to open an NFC slot or present a prompt, and it exits the
  /// process when it is done. Nothing of that exists in a release build.
  /// Writing Tools may not touch this app's text.
  ///
  /// Every text field here holds a credential or a service address: a
  /// PIN, a PUK, a card access number, a timestamp authority. Writing
  /// Tools offers to rewrite, summarise and proofread what is in them,
  /// which means handing it to a language model - and "Make Friendly"
  /// beside a PUK field is an offer no holder should be shown, let
  /// alone accept. Disabling it at the root reaches every field in
  /// every window.
  @ViewBuilder private var rootContent: some View {
    // Writing Tools is the feature being refused, and it does not exist
    // before iOS 18, so an older system needs nothing disabling.
    Group {
      contentForLaunchMode
        .writingToolsBehavior(.disabled)
    }
    #if DEBUG
      .modifier(DevErrorDisplay())
    #endif
    // Off the launch path for the reason in the initializer below:
    // withdrawing reads the driver configuration, a synchronous call
    // into `ctkd`, so it starts from the first screen rather than
    // from a launch that would wait on it. A Mac login launch shows no
    // screen, and MacAppDelegate starts it instead.
    .task { DisplacedRemoteCardWithdrawal.performOnce() }
  }

  /// The screen for this launch, before the app-wide modifiers.
  ///
  /// Test isolation lives in the credential stores, not here: UI-test
  /// launches render the real holder content so the suites can drive it.
  @ViewBuilder private var contentForLaunchMode: some View {
    #if DEBUG
      if let mode = DebugLaunchModes.sceneMode {
        DebugSceneRunnerView(mode: mode)
      } else {
        holderContent
      }
    #else
      holderContent
    #endif
  }

  /// The screen a holder actually came here for.
  @ViewBuilder private var holderContent: some View {
    #if os(macOS)
      ZStack(alignment: .bottomTrailing) {
        StatusView()
        if demoMode.isActive,
          !ProcessInfo.processInfo.arguments.contains("--hide-diagnostics")
        {
          VirtualIDCardOverlay {
            demoMode.setEditorPresented(true)
            showsVirtualCardEditor = true
          }
          .fixedSize()
          .padding(StatusLayout.overlayPadding)
        }
      }
      .sheet(
        isPresented: $showsVirtualCardEditor,
        onDismiss: {
          demoMode.setEditorPresented(false)
          NotificationCenter.default.post(
            name: VirtualIDCardOverlayNotification.editorDidDismiss,
            object: nil)
        },
        content: {
          VirtualIDCardEditor(demoMode: demoMode) {
            showsVirtualCardEditor = false
          }
          .frame(
            minWidth: StatusLayout.editorWidth,
            idealWidth: StatusLayout.editorWidth,
            minHeight: StatusLayout.editorHeight,
            idealHeight: StatusLayout.editorHeight)
        }
      )
      .onChange(of: demoMode.isEditorPresented) { _, presented in
        showsVirtualCardEditor = presented
      }
    #else
      ZStack(alignment: .bottomTrailing) {
        ReaderIdentityRootView()
        if demoMode.isActive,
          !ProcessInfo.processInfo.arguments.contains("--hide-diagnostics")
        {
          VirtualIDCardOverlay {
            demoMode.setEditorPresented(true)
            showsVirtualCardEditor = true
          }
          // Keep the overlay's hit-test surface on the floating control;
          // the parent overlay otherwise accepts the root view's full
          // proposal and can shield the product UI underneath it.
          .fixedSize()
        }
      }
      .accessibilityHidden(showsVirtualCardEditor)
      .allowsHitTesting(!showsVirtualCardEditor)
      .fullScreenCover(
        isPresented: $showsVirtualCardEditor,
        onDismiss: {
          demoMode.setEditorPresented(false)
          NotificationCenter.default.post(
            name: VirtualIDCardOverlayNotification.editorDidDismiss,
            object: nil)
        },
        content: {
          VirtualIDCardEditor(demoMode: demoMode) {
            showsVirtualCardEditor = false
          }
        }
      )
      .onChange(of: demoMode.isEditorPresented) { _, presented in
        showsVirtualCardEditor = presented
      }
    #endif
  }

  internal init() {
    // No test-mode early return: the credential stores isolate
    // themselves, and UI-test launches need the launch modes below.
    #if os(macOS)
      if Self.hostsUnitTests {
        NSApplication.shared.setActivationPolicy(.prohibited)
      }
      Self.configurePlatformDefaults()
    #endif

    Self.startRemoteServices()

    // A hold marks the next NFC field as its own registration field, and
    // clears the mark when it ends. A hold that never ends -- the app
    // killed with the panel up -- leaves the mark behind, and while it
    // stands a signing field publishes without taking the card session
    // it needs, so the signature that follows fails with TKError -7.
    // Nothing is being held at launch, so anything left here is stale.
    PrimeStore.clearRegistrationField()

    // Nothing that talks to another process belongs here. Handing the
    // card access number to the driver was done from this initializer
    // and it hung the app: reading the driver configuration is a
    // synchronous call into `ctkd`, so whenever `ctkd` was slow or
    // restarting the app blocked before it had a window to say so in.
    // It happens off the launch path now, from the status screen.
    //
    // The local signing server restores only a stored holder opt-in.
    #if os(macOS)
      #if FEATURE_SCS
        ScsService.shared.restore()
      #endif

      // The offered access number lives for the app run: the status
      // screen, or MacAppDelegate at a login launch, withdraws a stale
      // one once per run, and this withdraws the current one at quit.
      // Only with the feature: without it no number is offered, and
      // there is no group container to reach.
      #if FEATURE_CONTACTLESS
        QuitWithdrawal.observer = NotificationCenter.default.addObserver(
          forName: NSApplication.willTerminateNotification,
          object: nil,
          queue: nil
        ) { _ in
          CardCredentialStore.withdrawCardAccessNumberFromDriver()
        }
      #endif
    #endif

    // One entry point for every launch mode, and it lives behind DEBUG.
    // A shipped binary has no business offering to drive a signature,
    // least of all one that takes a PIN on the command line.
    #if DEBUG
      DebugLaunchModes.runBeforeScene()
    #endif

    #if DEBUG
      let args = ProcessInfo.processInfo.arguments
      #if os(iOS)
        if args.contains("--prime-mock-card") || args.contains("--prime-fake-card") {
          MockCardCertificate.primeSyntheticIdentity()
        }
      #endif
      DemoMode.shared.activateFromLaunchArguments()
      if args.contains("--open-document-signing") {
        // A requested signature with no card touches: the phone opens
        // its signing screen with the fictional document, the Mac seeds
        // its pile with it.
        var state = DemoMode.shared.state
        state.device.pendingSigningRequest = true
        DemoMode.shared.replace(with: state)
      }
    #endif
  }
}
