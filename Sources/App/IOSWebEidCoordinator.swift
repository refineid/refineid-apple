// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Combine
  import Foundation
  import notify

  /// Receives Web eID requests handed off from Mobile Safari over the shared
  /// App Group bridge and `refineid://web-eid?nonce=...`, drives the iOS NFC
  /// or reader ceremony sheet, and writes the signed response back for Safari.
  ///
  /// The launch URL nonce is the sole selector for claiming a Safari-initiated
  /// request, so unrelated queued requests can never substitute for the site
  /// the holder tapped.
  @MainActor
  internal final class IOSWebEidCoordinator: ObservableObject {
    // MARK: Nested Types

    internal typealias CardExecutor =
      @Sendable (
        WebEidCommand,
        String?,
        CardMaintenance.Transport,
        String?,
        @escaping @Sendable () -> Bool
      ) async -> Result<WebEidResponsePayload, WebEidCardFailure>

    internal typealias PrimedContextProvider = () -> PrimedContext

    internal struct ActiveSession: Equatable {
      internal let request: WebEidBridgeRequest
      internal let numbering: CredentialReferenceSet
      internal let pinLengths: CardPinLengths
      internal let hasStoredCardAccessNumber: Bool
      internal var requiresCardAccessNumberEntry: Bool
      internal var retryMessage: String?
      internal var isBusy: Bool
    }

    internal enum Phase: Equatable {
      case idle
      case prompting(ActiveSession)
      case blockingNotice(origin: String, title: String, message: String)
      case completed(origin: String, title: String)
    }

    internal struct PrimedContext: Equatable {
      internal let numbering: CredentialReferenceSet
      internal let hasStoredCan: Bool
    }

    private enum Constants {
      static let uninitializedToken: Int32 = -1
    }

    // MARK: Static Properties

    internal static let shared = IOSWebEidCoordinator()

    // MARK: Properties

    @Published internal var phase: Phase = .idle

    internal let store: WebEidBridgeStore
    internal let executor: CardExecutor
    internal let notifyResponse: () -> Void
    internal var expiryTask: Task<Void, Never>?
    internal var executionTask: Task<Void, Never>?
    internal var activeLatch: CancellationLatch?

    private let primedContextProvider: PrimedContextProvider
    private var cancelNotificationToken: Int32 = Constants.uninitializedToken
    private var started = false

    // MARK: Computed Properties

    internal var isPresented: Bool {
      phase != .idle
    }

    internal var isBusy: Bool {
      if case .prompting(let session) = phase {
        return session.isBusy
      }
      return executionTask != nil
    }

    private var isOccupied: Bool {
      if executionTask != nil {
        return true
      }
      if case .prompting = phase {
        return true
      }
      return false
    }

    // MARK: Lifecycle

    private convenience init() {
      self.init(
        store: .shared,
        executor: { command, pin, transport, cardAccessNumber, shouldContinue in
          await WebEidCardRunner.executeOnCard(
            command: command,
            pin: pin,
            transport: transport,
            cardAccessNumber: cardAccessNumber,
            shouldContinue: shouldContinue
          )
        },
        notifyResponse: {
          // Keeps the shared App Group response signal consistent with macOS.
          notify_post(WebEidValues.responseNotification)
        },
        primedContextProvider: Self.livePrimedContext
      )
    }

    internal init(
      store: WebEidBridgeStore,
      executor: @escaping CardExecutor,
      notifyResponse: @escaping () -> Void,
      primedContextProvider: @escaping PrimedContextProvider
    ) {
      self.store = store
      self.executor = executor
      self.notifyResponse = notifyResponse
      self.primedContextProvider = primedContextProvider
    }

    // MARK: Functions

    private static func livePrimedContext() -> PrimedContext {
      let primed = PrimeStore.storedIdentities().first
      let numbering = primed?.cardNumbering ?? .estonian2025
      #if FEATURE_CONTACTLESS
        let hasStoredCan = CardMaintenance.offeredAccessNumber(nil) != nil
      #else
        let hasStoredCan = false
      #endif
      return PrimedContext(
        numbering: numbering,
        hasStoredCan: hasStoredCan
      )
    }

    /// Registers Darwin cancellation notification listening so Safari tab
    /// closes or banner cancellations abort an active pre-execution sheet.
    internal func start() {
      guard !started else { return }
      let status = notify_register_dispatch(
        WebEidValues.cancelNotification,
        &cancelNotificationToken,
        DispatchQueue.main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.checkExternalCancellation()
        }
      }
      if status == NOTIFY_STATUS_OK {
        started = true
      }
    }

    /// Handles a `refineid://web-eid?nonce=<UUID>` launch URL from Mobile Safari.
    ///
    /// Claims only the request identified by `nonce`; unknown or expired nonces
    /// leave every other pending request untouched.
    @discardableResult
    internal func handleOpenURL(_ url: URL) -> Bool {
      guard let nonce = WebEidValues.nonce(fromIOSLaunchURL: url) else {
        return false
      }
      if case .prompting(let active) = phase, active.request.nonce == nonce {
        checkExternalCancellation()
        return true
      }
      guard !store.isCancelled(nonce: nonce) else {
        store.removeRequest(nonce: nonce)
        store.removeCancellation(nonce: nonce)
        return false
      }
      guard let request = store.takePendingRequest(nonce: nonce) else {
        return false
      }
      accept(request)
      return true
    }

    /// Aborts an active ceremony if Safari recorded cancellation for its nonce
    /// (for example from the banner or a closed/reloaded tab).
    internal func checkExternalCancellation() {
      guard case .prompting(let session) = phase else { return }
      guard store.isCancelled(nonce: session.request.nonce) else { return }
      activeLatch?.trip()
      if !session.isBusy {
        store.removeCancellation(nonce: session.request.nonce)
      }
      expiryTask?.cancel()
      expiryTask = nil
      // Leave executionTask non-nil until the task drains so a successor cannot race it.
      executionTask?.cancel()
      phase = .idle
    }

    /// Cancels the active request and delivers `ERR_WEBEID_USER_CANCELLED`.
    internal func cancel() {
      activeLatch?.trip()
      expiryTask?.cancel()
      expiryTask = nil
      // Leave executionTask non-nil until the task drains so a successor cannot race it.
      executionTask?.cancel()
      if case .prompting(let session) = phase {
        _ = deliver(
          WebEidBridgeResponse(nonce: session.request.nonce, error: WebEidLabels.cancelledError),
          expiresAt: session.request.expiresAt
        )
      }
      phase = .idle
    }

    /// Dismisses a completed or blocking-notice sheet, or cancels if prompting.
    internal func handleSheetDismissed() {
      if case .prompting = phase {
        cancel()
        return
      }
      phase = .idle
    }

    /// Clears a finished completion state once the user switches back to Safari.
    internal func dismissCompletedIfNeeded() {
      if case .completed = phase {
        phase = .idle
      }
    }

    @discardableResult
    internal func deliver(_ response: WebEidBridgeResponse, expiresAt: Date) -> Bool {
      let deliveryDeadline = expiresAt.addingTimeInterval(WebEidValues.responseDeliveryGraceSeconds)
      guard Date() < deliveryDeadline else { return false }
      guard store.writeResponse(response) else { return false }
      notifyResponse()
      return true
    }

    private func accept(_ request: WebEidBridgeRequest) {
      guard request.expiresAt > Date() else {
        _ = deliver(
          WebEidBridgeResponse(nonce: request.nonce, error: WebEidLabels.timeoutError),
          expiresAt: request.expiresAt
        )
        return
      }
      if case .status = request.command {
        _ = deliver(
          WebEidBridgeResponse(
            nonce: request.nonce,
            payload: .status(version: WebEidValues.compatibleProtocolVersion)
          ),
          expiresAt: request.expiresAt
        )
        return
      }
      if isOccupied {
        _ = deliver(
          WebEidBridgeResponse(
            nonce: request.nonce,
            error: WebEidError(
              code: .actionPending,
              message: "Another Web eID request is already in progress"
            )
          ),
          expiresAt: request.expiresAt
        )
        return
      }
      let context = primedContextProvider()
      let session = ActiveSession(
        request: request,
        numbering: context.numbering,
        pinLengths: CardPinLengths.notListed(numbering: context.numbering),
        hasStoredCardAccessNumber: context.hasStoredCan,
        requiresCardAccessNumberEntry: !context.hasStoredCan,
        retryMessage: nil,
        isBusy: false
      )
      phase = .prompting(session)
      scheduleExpiry(for: request)
    }

    private func scheduleExpiry(for request: WebEidBridgeRequest) {
      expiryTask?.cancel()
      let remaining = request.expiresAt.timeIntervalSinceNow
      guard remaining > 0 else {
        if case .prompting(let active) = phase, active.request.nonce == request.nonce {
          finishWithError(WebEidLabels.timeoutError, session: active, showNotice: nil)
        }
        return
      }
      expiryTask = Task { [weak self] in
        try? await Task.sleep(for: .seconds(remaining))
        guard let self, !Task.isCancelled else { return }
        if case .prompting(let active) = phase, active.request.nonce == request.nonce {
          finishWithError(WebEidLabels.timeoutError, session: active, showNotice: nil)
        }
      }
    }
  }

#endif
