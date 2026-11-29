// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation
  import Testing

  @testable import RefineIDTestHost

  /// Edge-case coverage for external cancellation and App Group write failure.
  extension IOSWebEidCoordinatorTests {
    private final class CoordinatorBox: @unchecked Sendable {
      var coordinator: IOSWebEidCoordinator?
    }

    @Test("Safari cancellation marker aborts claimed prompt without touching the card")
    internal func externalCancellationAbortsClaimedSession() throws {
      let (dir, store) = try Self.makeTempBridgeStore()
      defer { try? FileManager.default.removeItem(at: dir) }

      let request = try Self.makeAuthRequest()
      #expect(store.writeRequest(request))

      let payload = Self.makeSampleAuthPayload()
      let calls = LockedIndex()
      let coordinator = Self.makeCoordinator(
        store: store,
        notifyResponse: { _ = () },
        executor: { _, _, _, _, _ in
          _ = calls.next()
          return .success(payload)
        }
      )

      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: request.nonce)))
      #expect(store.writeCancellation(nonce: request.nonce))
      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)

      #expect(coordinator.phase == .idle)
      #expect(calls.next() == 0)
      #expect(!store.isCancelled(nonce: request.nonce))
    }

    @Test("Failed App Group response write surfaces blocking error instead of completion")
    internal func failedBridgeWriteNeverReportsCompleted() async throws {
      let (dir, store) = try Self.makeTempBridgeStore()
      defer { try? FileManager.default.removeItem(at: dir) }

      let request = try Self.makeAuthRequest()
      #expect(store.writeRequest(request))

      let payload = Self.makeSampleAuthPayload()
      let coordinator = Self.makeCoordinator(
        store: store,
        notifyResponse: { _ = () },
        executor: { _, _, _, _, _ in
          try? FileManager.default.removeItem(at: dir)
          FileManager.default.createFile(atPath: dir.path, contents: Data())
          return .success(payload)
        }
      )

      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: request.nonce)))
      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)

      guard case .blockingNotice = coordinator.phase else {
        Issue.record("Expected blockingNotice when App Group response write fails")
        return
      }
    }

    @Test("Safari cancellation during execution latches false and suppresses response delivery")
    internal func midExecutionCancellationSuppressesResponse() async throws {
      let (dir, store) = try Self.makeTempBridgeStore()
      defer { try? FileManager.default.removeItem(at: dir) }

      let request = try Self.makeAuthRequest()
      #expect(store.writeRequest(request))

      let payload = Self.makeSampleAuthPayload()
      let box = CoordinatorBox()
      let coordinator = Self.makeCoordinator(
        store: store,
        notifyResponse: { _ = () },
        executor: { _, _, _, _, shouldContinue in
          _ = store.writeCancellation(nonce: request.nonce)
          await MainActor.run {
            box.coordinator?.checkExternalCancellation()
          }
          #expect(!shouldContinue())
          return .success(payload)
        }
      )
      box.coordinator = coordinator

      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: request.nonce)))
      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)

      #expect(coordinator.phase == .idle)
      #expect(store.takeResponse(nonce: request.nonce) == nil)
      #expect(!store.isCancelled(nonce: request.nonce))
    }
  }

#endif
