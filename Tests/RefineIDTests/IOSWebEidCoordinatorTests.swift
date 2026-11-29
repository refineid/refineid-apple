// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import CardCore
  import Foundation
  import Testing

  @testable import RefineIDTestHost

  @MainActor
  @Suite("iOS Web eID coordinator")
  internal struct IOSWebEidCoordinatorTests {
    // MARK: Nested Types

    internal enum Fixtures {
      internal static let origin = "https://tara.ria.ee"
      internal static let challengeNonce = String(
        repeating: "A",
        count: WebEidValues.minimumChallengeNonceLength
      )
      internal static let lifetimeSeconds: TimeInterval = 120
      internal static let pollIntervalMilliseconds = 10
      internal static let maxWaitIterations = 200
      internal static let remainingAboveFloor: UInt8 = 2
      internal static let remainingAtFloor: UInt8 = 1
      internal static let sampleCertificateBase64 = Data("synthetic-certificate".utf8)
        .base64EncodedString()
      internal static let sampleSignatureBase64 = Data("synthetic-signature".utf8)
        .base64EncodedString()
      internal static let sampleHashBase64 = Data("synthetic-hash".utf8).base64EncodedString()
      internal static let syntheticPin1 = "1234"
      internal static let syntheticPin2 = "12345"
    }

    internal final class LockedIndex: @unchecked Sendable {
      private let lock = NSLock()
      private var value = 0

      internal func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value += 1
        return current
      }
    }

    // MARK: Static Functions

    internal static func makeTempBridgeStore() throws -> (URL, WebEidBridgeStore) {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("refineid-ios-webeid-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      return (dir, WebEidBridgeStore(directory: dir))
    }

    internal static func makeAuthRequest() throws -> WebEidBridgeRequest {
      let origin = try #require(WebEidOrigin(Fixtures.origin))
      let now = Date()
      return WebEidBridgeRequest(
        nonce: UUID(),
        createdAt: now,
        expiresAt: now.addingTimeInterval(Fixtures.lifetimeSeconds),
        command: .authenticate(
          origin: origin,
          challengeNonce: Fixtures.challengeNonce,
          lang: "et"
        )
      )
    }

    internal static func makeSignRequest() throws -> WebEidBridgeRequest {
      let origin = try #require(WebEidOrigin(Fixtures.origin))
      let certData = try #require(Data(base64Encoded: Fixtures.sampleCertificateBase64))
      let hashData = try #require(Data(base64Encoded: Fixtures.sampleHashBase64))
      let now = Date()
      return WebEidBridgeRequest(
        nonce: UUID(),
        createdAt: now,
        expiresAt: now.addingTimeInterval(Fixtures.lifetimeSeconds),
        command: .sign(
          WebEidCommand.SignRequest(
            origin: origin,
            certificateDER: certData,
            hash: hashData,
            hashFunction: .sha384,
            lang: "et"
          )
        )
      )
    }

    internal static func makeCoordinator(
      store: WebEidBridgeStore,
      notifyResponse: @escaping () -> Void,
      executor: @escaping IOSWebEidCoordinator.CardExecutor
    ) -> IOSWebEidCoordinator {
      IOSWebEidCoordinator(
        store: store,
        executor: executor,
        notifyResponse: notifyResponse,
        primedContextProvider: {
          IOSWebEidCoordinator.PrimedContext(
            numbering: .estonian2025,
            hasStoredCan: true
          )
        }
      )
    }

    internal static func makeSampleAuthPayload() -> WebEidResponsePayload {
      .authenticate(
        WebEidResponsePayload.AuthenticationToken(
          unverifiedCertificate: Fixtures.sampleCertificateBase64,
          algorithm: WebEidValues.jwsEs384,
          signature: Fixtures.sampleSignatureBase64,
          format: WebEidValues.tokenFormat,
          appVersion: WebEidValues.appVersionPrefix + WebEidCardRunner.currentAppVersion()
        )
      )
    }

    internal static func waitUntilNotBusy(_ coordinator: IOSWebEidCoordinator) async {
      for _ in 0..<Fixtures.maxWaitIterations {
        if !coordinator.isBusy {
          return
        }
        try? await Task.sleep(for: .milliseconds(Fixtures.pollIntervalMilliseconds))
      }
    }

    // MARK: Functions

    @Test("URL handoff selects only its targeted nonce and completes over NFC")
    internal func urlHandoffSelectsTargetNonceAndCompletes() async throws {
      let (dir, store) = try Self.makeTempBridgeStore()
      defer { try? FileManager.default.removeItem(at: dir) }

      let older = try Self.makeAuthRequest()
      let target = try Self.makeAuthRequest()
      #expect(store.writeRequest(older))
      #expect(store.writeRequest(target))

      let expectedPayload = Self.makeSampleAuthPayload()
      var notifyCount = 0
      let coordinator = Self.makeCoordinator(
        store: store,
        notifyResponse: { notifyCount += 1 },
        executor: { _, _, transport, _, _ in
          #expect(transport == .nearField)
          return .success(expectedPayload)
        }
      )

      let unknownURL = WebEidValues.iosLaunchURL(nonce: UUID())
      #expect(!coordinator.handleOpenURL(unknownURL))
      #expect(coordinator.phase == .idle)
      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: target.nonce)))
      guard case .prompting(let session) = coordinator.phase else {
        Issue.record("Expected prompting phase for targeted nonce")
        return
      }
      #expect(session.request.nonce == target.nonce)
      #expect(store.takePendingRequest(nonce: older.nonce) == older)

      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)
      guard case .completed(let origin, _) = coordinator.phase else {
        Issue.record("Expected completed phase after successful NFC authentication")
        return
      }
      #expect(origin == Fixtures.origin)
      #expect(notifyCount == 1)
      #expect(try #require(store.takeResponse(nonce: target.nonce)).payload == expectedPayload)
      coordinator.dismissCompletedIfNeeded()
      #expect(coordinator.phase == .idle)
    }

    @Test("Estonian unchanged PIN 2 blocks signing and delivers cancellation to Safari")
    internal func estonianInitialPin2ChangeRequiredBlocksSigning() async throws {
      let (dir, store) = try Self.makeTempBridgeStore()
      defer { try? FileManager.default.removeItem(at: dir) }

      let request = try Self.makeSignRequest()
      #expect(store.writeRequest(request))

      let coordinator = Self.makeCoordinator(
        store: store,
        notifyResponse: { _ = () },
        executor: { _, _, _, _, _ in .failure(.pin2RequiresChangeBeforeSigning) }
      )

      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: request.nonce)))
      coordinator.submit(pin: Fixtures.syntheticPin2, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)

      guard case .blockingNotice(let origin, _, let message) = coordinator.phase else {
        Issue.record("Expected blockingNotice phase for unchanged Estonian PIN 2")
        return
      }
      #expect(origin == Fixtures.origin)
      #expect(!message.isEmpty)
      #expect(try #require(store.takeResponse(nonce: request.nonce)).error?.code == .userCancelled)
    }

    @Test("Wrong PIN retries above floor, refuses at floor, and NFC miss reveals CAN entry")
    internal func retryAndFloorTransitionsAndNfcMiss() async throws {
      let (dir, store) = try Self.makeTempBridgeStore()
      defer { try? FileManager.default.removeItem(at: dir) }

      let request = try Self.makeAuthRequest()
      #expect(store.writeRequest(request))

      let aboveFloor = try #require(RetryCount(attemptsRemaining: Fixtures.remainingAboveFloor))
      let atFloor = try #require(RetryCount(attemptsRemaining: Fixtures.remainingAtFloor))
      let outcomes: [Result<WebEidResponsePayload, WebEidCardFailure>] = [
        .failure(.noCard),
        .failure(.pinRejected(remaining: aboveFloor)),
        .failure(.pinRejected(remaining: atFloor)),
      ]
      let cursor = LockedIndex()
      let coordinator = Self.makeCoordinator(
        store: store,
        notifyResponse: { _ = () },
        executor: { _, _, _, _, _ in outcomes[cursor.next()] }
      )

      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: request.nonce)))

      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)
      guard case .prompting(let afterMiss) = coordinator.phase else {
        Issue.record("Expected prompting after NFC miss")
        return
      }
      #expect(afterMiss.requiresCardAccessNumberEntry)

      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)
      guard case .prompting(let afterWrongPin) = coordinator.phase else {
        Issue.record("Expected retryable prompting when remaining attempts stay above floor")
        return
      }
      #expect(afterWrongPin.retryMessage != nil)
      #expect(store.takeResponse(nonce: request.nonce) == nil)

      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)
      guard case .blockingNotice = coordinator.phase else {
        Issue.record("Expected blockingNotice when remaining attempts reach floor")
        return
      }
      #expect(try #require(store.takeResponse(nonce: request.nonce)).error?.code == .userCancelled)
    }

    @Test("Concurrent request receives ERR_WEBEID_ACTION_PENDING and cancel delivers userCancelled")
    internal func concurrentRequestRejectedAndCancelDeliversError() throws {
      let (dir, store) = try Self.makeTempBridgeStore()
      defer { try? FileManager.default.removeItem(at: dir) }

      let first = try Self.makeAuthRequest()
      let second = try Self.makeAuthRequest()
      #expect(store.writeRequest(first))
      #expect(store.writeRequest(second))

      let coordinator = Self.makeCoordinator(
        store: store,
        notifyResponse: { _ = () },
        executor: { _, _, _, _, _ in .failure(.cardError) }
      )

      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: first.nonce)))
      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: second.nonce)))
      #expect(try #require(store.takeResponse(nonce: second.nonce)).error?.code == .actionPending)

      coordinator.cancel()
      #expect(coordinator.phase == .idle)
      #expect(try #require(store.takeResponse(nonce: first.nonce)).error?.code == .userCancelled)
    }
  }

#endif
