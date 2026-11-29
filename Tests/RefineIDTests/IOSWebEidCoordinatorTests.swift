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

    private enum Fixtures {
      static let origin = "https://tara.ria.ee"
      static let challengeNonce = String(
        repeating: "A",
        count: WebEidValues.minimumChallengeNonceLength
      )
      static let lifetimeSeconds: TimeInterval = 120
      static let pollIntervalMilliseconds = 10
      static let maxWaitIterations = 200
      static let remainingAboveFloor: UInt8 = 2
      static let remainingAtFloor: UInt8 = 1
      static let sampleCertificateBase64 = Data("synthetic-certificate".utf8).base64EncodedString()
      static let sampleSignatureBase64 = Data("synthetic-signature".utf8).base64EncodedString()
      static let sampleHashBase64 = Data("synthetic-hash".utf8).base64EncodedString()
      static let syntheticPin1 = "1234"
      static let syntheticPin2 = "12345"
    }

    private final class LockedIndex: @unchecked Sendable {
      private let lock = NSLock()
      private var value = 0

      func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value += 1
        return current
      }
    }

    // MARK: Static Functions

    private static func makeTempBridgeStore() throws -> (URL, WebEidBridgeStore) {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("refineid-ios-webeid-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      return (dir, WebEidBridgeStore(directory: dir))
    }

    private static func makeAuthRequest(nonce: UUID = UUID()) throws -> WebEidBridgeRequest {
      let origin = try #require(WebEidOrigin(Fixtures.origin))
      let now = Date()
      return WebEidBridgeRequest(
        nonce: nonce,
        createdAt: now,
        expiresAt: now.addingTimeInterval(Fixtures.lifetimeSeconds),
        command: .authenticate(
          origin: origin,
          challengeNonce: Fixtures.challengeNonce,
          lang: "et"
        )
      )
    }

    private static func makeSignRequest(nonce: UUID = UUID()) throws -> WebEidBridgeRequest {
      let origin = try #require(WebEidOrigin(Fixtures.origin))
      let certData = try #require(Data(base64Encoded: Fixtures.sampleCertificateBase64))
      let hashData = try #require(Data(base64Encoded: Fixtures.sampleHashBase64))
      let now = Date()
      return WebEidBridgeRequest(
        nonce: nonce,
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

    private static func makeCoordinator(
      store: WebEidBridgeStore,
      holderName: String?,
      notifyResponse: @escaping () -> Void,
      executor: @escaping IOSWebEidCoordinator.CardExecutor
    ) -> IOSWebEidCoordinator {
      IOSWebEidCoordinator(
        store: store,
        executor: executor,
        notifyResponse: notifyResponse,
        primedContextProvider: {
          IOSWebEidCoordinator.PrimedContext(
            holderName: holderName,
            numbering: .estonian2025,
            hasStoredCan: true
          )
        }
      )
    }

    private static func waitUntilNotBusy(_ coordinator: IOSWebEidCoordinator) async {
      for _ in 0..<Fixtures.maxWaitIterations {
        if !coordinator.isBusy {
          return
        }
        try? await Task.sleep(for: .milliseconds(Fixtures.pollIntervalMilliseconds))
      }
    }

    // MARK: Functions

    @Test("URL handoff claims request, executes over NFC, and writes response")
    internal func urlHandoffAuthenticatesAndCompletes() async throws {
      let (dir, store) = try Self.makeTempBridgeStore()
      defer { try? FileManager.default.removeItem(at: dir) }

      let request = try Self.makeAuthRequest()
      #expect(store.writeRequest(request))

      let expectedPayload = WebEidResponsePayload.authenticate(
        WebEidResponsePayload.AuthenticationToken(
          unverifiedCertificate: Fixtures.sampleCertificateBase64,
          algorithm: WebEidValues.jwsEs384,
          signature: Fixtures.sampleSignatureBase64,
          format: WebEidValues.tokenFormat,
          appVersion: WebEidValues.appVersionPrefix + "26.11.29"
        )
      )
      var notifyCount = 0
      let coordinator = Self.makeCoordinator(
        store: store,
        holderName: "JAAK-KRISTJAN JOEORG",
        notifyResponse: { notifyCount += 1 },
        executor: { _, _, transport, _ in
          #expect(transport == .nearField)
          return .success(expectedPayload)
        }
      )

      let invalid = try #require(
        URL(string: "refineid://unknown?nonce=\(request.nonce.uuidString)")
      )
      #expect(!coordinator.handleOpenURL(invalid))
      #expect(coordinator.phase == .idle)
      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: request.nonce)))
      guard case .prompting(let session) = coordinator.phase else {
        Issue.record("Expected prompting phase after valid URL handoff")
        return
      }
      #expect(session.request.nonce == request.nonce)
      #expect(!session.requiresCardAccessNumberEntry)

      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)
      guard case .completed(let origin, _) = coordinator.phase else {
        Issue.record("Expected completed phase after successful NFC authentication")
        return
      }
      #expect(origin == Fixtures.origin)
      #expect(notifyCount == 1)
      #expect(try #require(store.takeResponse(nonce: request.nonce)).payload == expectedPayload)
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
        holderName: nil,
        notifyResponse: { _ = () },
        executor: { _, _, _, _ in .failure(.pin2RequiresChangeBeforeSigning) }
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
        holderName: nil,
        notifyResponse: { _ = () },
        executor: { _, _, _, _ in outcomes[cursor.next()] }
      )

      #expect(coordinator.handleOpenURL(WebEidValues.iosLaunchURL(nonce: request.nonce)))

      coordinator.submit(pin: Fixtures.syntheticPin1, cardAccessNumber: nil, transport: .nearField)
      await Self.waitUntilNotBusy(coordinator)
      guard case .prompting(let afterMiss) = coordinator.phase else {
        Issue.record("Expected prompting after NFC miss")
        return
      }
      #expect(afterMiss.requiresCardAccessNumberEntry)
      #expect(afterMiss.retryMessage != nil)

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
        holderName: nil,
        notifyResponse: { _ = () },
        executor: { _, _, _, _ in .failure(.cardError) }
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
