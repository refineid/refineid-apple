// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Combine
  import Foundation
  import notify

  /// Receives Web eID requests handed off from Mobile Safari over the shared
  /// App Group bridge and `refineid://web-eid?nonce=...`, drives the iOS NFC
  /// or reader ceremony sheet, and writes the signed response back for Safari.
  @MainActor
  internal final class IOSWebEidCoordinator: ObservableObject {
    // MARK: Nested Types

    internal typealias CardExecutor =
      @Sendable (
        WebEidCommand,
        String?,
        CardMaintenance.Transport,
        String?
      ) async -> Result<WebEidResponsePayload, WebEidCardFailure>

    internal typealias PrimedContextProvider = () -> PrimedContext

    internal struct ActiveSession: Equatable {
      internal let request: WebEidBridgeRequest
      internal let holderName: String?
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
      internal let holderName: String?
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

    private let primedContextProvider: PrimedContextProvider
    private var notificationToken: Int32 = Constants.uninitializedToken
    private var started = false

    // MARK: Computed Properties

    internal var isPresented: Bool {
      phase != .idle
    }

    internal var isBusy: Bool {
      if case .prompting(let session) = phase {
        return session.isBusy
      }
      return false
    }

    // MARK: Lifecycle

    private convenience init() {
      self.init(
        store: .shared,
        executor: { command, pin, transport, cardAccessNumber in
          await WebEidCardRunner.executeOnCard(
            command: command,
            pin: pin,
            transport: transport,
            cardAccessNumber: cardAccessNumber
          )
        },
        notifyResponse: {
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
      let holderName = PrimeStore.primedHolderNames().first
      let numbering = primed?.cardNumbering ?? .estonian2025
      #if FEATURE_CONTACTLESS
        let hasStoredCan = CardMaintenance.offeredAccessNumber(nil) != nil
      #else
        let hasStoredCan = false
      #endif
      return PrimedContext(
        holderName: holderName,
        numbering: numbering,
        hasStoredCan: hasStoredCan
      )
    }

    /// Registers Darwin notification listening and drains any waiting request.
    internal func start() {
      guard !started else { return }
      let status = notify_register_dispatch(
        WebEidValues.requestNotification,
        &notificationToken,
        DispatchQueue.main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.drainPendingRequests()
        }
      }
      if status == NOTIFY_STATUS_OK {
        started = true
      }
      drainPendingRequests()
    }

    /// Handles a `refineid://web-eid?nonce=<UUID>` launch URL from Mobile Safari.
    @discardableResult
    internal func handleOpenURL(_ url: URL) -> Bool {
      guard let nonce = WebEidValues.nonce(fromIOSLaunchURL: url) else {
        return false
      }
      if case .prompting(let active) = phase, active.request.nonce == nonce {
        return true
      }
      if let request = store.takePendingRequest(nonce: nonce) {
        accept(request)
      } else {
        drainPendingRequests()
      }
      return true
    }

    /// Claims any pending unexpired bridge requests from the shared App Group.
    internal func drainPendingRequests() {
      while let request = store.takeOldestPendingRequest() {
        accept(request)
      }
    }

    /// Cancels the active request and delivers `ERR_WEBEID_USER_CANCELLED`.
    internal func cancel() {
      executionTask?.cancel()
      executionTask = nil
      expiryTask?.cancel()
      expiryTask = nil
      if case .prompting(let session) = phase {
        deliver(
          WebEidBridgeResponse(nonce: session.request.nonce, error: WebEidLabels.cancelledError),
          expiresAt: session.request.expiresAt
        )
      }
      phase = .idle
      drainPendingRequests()
    }

    /// Dismisses a completed or blocking-notice sheet and drains any queued work.
    internal func handleSheetDismissed() {
      if case .prompting = phase {
        cancel()
        return
      }
      phase = .idle
      drainPendingRequests()
    }

    /// Clears a finished completion state once the user switches back to Safari.
    internal func dismissCompletedIfNeeded() {
      if case .completed = phase {
        phase = .idle
      }
    }

    internal func deliver(_ response: WebEidBridgeResponse, expiresAt: Date) {
      guard Date() < expiresAt else { return }
      _ = store.writeResponse(response)
      notifyResponse()
    }

    private func accept(_ request: WebEidBridgeRequest) {
      guard request.expiresAt > Date() else { return }
      if case .status = request.command {
        deliver(
          WebEidBridgeResponse(
            nonce: request.nonce,
            payload: .status(version: WebEidValues.compatibleProtocolVersion)
          ),
          expiresAt: request.expiresAt
        )
        return
      }
      if case .prompting = phase {
        deliver(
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
        holderName: context.holderName,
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
