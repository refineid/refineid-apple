// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(macOS)

  import CardCore
  import Foundation
  #if REFINEID_REMOTE_CARD
    import RappEngine
  #endif
  import Testing

  @testable import RefineIDTestHost

  /// Every signing failure names its own cause and waits to be acknowledged.
  @Suite
  internal struct SigningFailureMessageTests {
    #if REFINEID_REMOTE_CARD
      private static let remoteFailures: [Error] = [
        DocumentSigner.Failure.remote(.noSignature),
        DocumentSigner.Failure.remote(.unverifiedSignature),
        DocumentSigner.Failure.remote(.unusableCertificate),
        RappRequesterClientError.noSelectedPair,
        RappRequesterClientError.timedOut,
        RappRequesterClientError.transport,
        RappRequesterClientError.terminal(.userCancelled),
        RappRequesterClientError.terminal(.operationExpired),
        RappRequesterClientError.terminal(.busy),
        RappRequesterClientError.terminal(.unsupportedParameter),
        RappRequesterClientError.terminal(.retryFloor),
        RappRequesterClientError.terminal(.cardError),
      ]
    #endif

    #if REFINEID_REMOTE_CARD

      @Test
      internal func eachRemoteCauseHasItsOwnMessage() {
        let messages = Self.remoteFailures.map(DocumentSigningMessage.message(for:))
        #expect(Set(messages).count == messages.count)
      }
    #endif

    #if REFINEID_REMOTE_CARD

      @Test
      internal func noRemoteCauseReadsAsAGenericCardFailure() {
        let cardFailure = DocumentSigningMessage.message(
          for: DocumentSigner.Failure.card(.failed))
        for failure in Self.remoteFailures {
          #expect(DocumentSigningMessage.message(for: failure) != cardFailure)
        }
      }
    #endif

    #if REFINEID_REMOTE_CARD

      @Test
      internal func everyRegisteredErrorHasAMessage() {
        for reason in RappTerminalReason.allCases {
          #expect(
            !DocumentSigningMessage.message(for: RappRequesterClientError.terminal(reason))
              .isEmpty)
        }
      }
    #endif

    #if REFINEID_REMOTE_CARD

      @Test
      internal func thePhoneRetryFloorMatchesTheLocalOne() {
        #expect(
          DocumentSigningMessage.message(for: RappRequesterClientError.terminal(.retryFloor))
            == DocumentSigningMessage.message(
              for: DocumentSigner.Failure.card(.floorRefused(.refuseLowAttempts))))
      }
    #endif

    @Test
    internal func aFloorRefusalNamesPin2AndPointsToThePuk() {
      let message = DocumentSigningMessage.message(
        for: DocumentSigner.Failure.card(.floorRefused(.refuseLowAttempts)))
      #expect(
        message.range(of: CredentialLabels.name(for: .pin2), options: .caseInsensitive)
          != nil)
      #expect(message.contains("PUK"))
    }

    #if REFINEID_REMOTE_CARD

      @Test
      internal func aPhoneThatCouldNotSignReadsAsNoSignature() {
        #expect(
          DocumentSigningMessage.message(for: RappRequesterClientError.terminal(.operationFailed))
            == DocumentSigningMessage.message(for: DocumentSigner.Failure.remote(.noSignature)))
      }
    #endif

    @Test
    internal func aCauseSharedByThePileIsSaidOnce() throws {
      let message = try #require(
        SignDocumentModel.pileFailure([
          (name: "first.pdf", message: "Cause."),
          (name: "second.pdf", message: "Cause."),
        ]))
      #expect(message == "first.pdf\nsecond.pdf\n\nCause.")
    }

    @Test
    internal func distinctCausesAreListedPerDocument() throws {
      let message = try #require(
        SignDocumentModel.pileFailure([
          (name: "first.pdf", message: "One."),
          (name: "second.pdf", message: "Other."),
        ]))
      #expect(message == "first.pdf: One.\nsecond.pdf: Other.")
      #expect(SignDocumentModel.pileFailure([]) == nil)
    }

    @Test
    internal func timestampFailuresHaveDistinctMessages() {
      let networkFailure = DocumentSigner.Failure.network(
        TimestampClient.Failure.authorityDidNotAnswer("offline")
      )
      let declinedFailure = DocumentSigner.Failure.network(
        TimestampClient.Failure.authorityDeclined
      )
      let untrustedFailure = DocumentSigner.Failure.network(
        TimestampClient.Failure.untrustedAuthority
      )
      let listsUnavailableFailure = DocumentSigner.Failure.network(
        TimestampClient.Failure.trustedListsUnavailable
      )
      let invalidFailure = DocumentSigner.Failure.network(
        TimestampClient.Failure.invalidToken(.invalidSignature)
      )
      let invalidResponseFailure = DocumentSigner.Failure.network(
        TimestampClient.Failure.invalidResponse(.nonceMismatch)
      )
      let randomFailure = DocumentSigner.Failure.network(
        TimestampClient.Failure.randomUnavailable
      )
      let failures = [
        networkFailure,
        declinedFailure,
        untrustedFailure,
        listsUnavailableFailure,
        invalidFailure,
        randomFailure,
      ]
      let messages = failures.map(DocumentSigningMessage.message(for:))
      #expect(Set(messages).count == messages.count)
      let expectedEu =
        Bundle.main.preferredLocalizations.first == "et" ? "EL" : "EU"
      #expect(DocumentSigningMessage.message(for: untrustedFailure).contains(expectedEu))
      #expect(
        DocumentSigningMessage.message(for: listsUnavailableFailure).contains(expectedEu))
      #expect(
        DocumentSigningMessage.message(for: invalidResponseFailure)
          == DocumentSigningMessage.message(for: invalidFailure)
      )
      #expect(
        DocumentSigningMessage.message(
          for: DocumentSigner.Failure.network(TimestampClient.Failure.noNetworkConnection)
        ) == DocumentSigningMessage.message(for: networkFailure)
      )
    }

    @Test
    internal func anUncoveredArchiveTimestampIsNamedNotGeneric() {
      let pades = DocumentSigningMessage.message(
        for: DocumentSigner.Failure.archiveTimestampUncovered
      )
      let asic = DocumentSigningMessage.message(
        for: AsicSigner.Failure.archiveTimestampUncovered
      )
      let generic = DocumentSigningMessage.message(for: URLError(.timedOut))
      #expect(pades == asic)
      #expect(pades != generic)
    }

    @Test
    @MainActor
    internal func aFailureWaitsUntilAcknowledged() {
      let model = SignDocumentModel()
      model.report("Cause.")
      #expect(model.unacknowledgedFailure == "Cause.")
      model.acknowledgeFailure()
      #expect(model.unacknowledgedFailure == nil)
    }

    @Test
    @MainActor
    internal func aPileReportsOnceWhenFinished() {
      let model = SignDocumentModel()
      model.beginPile()
      model.report("First cause.")
      #expect(model.unacknowledgedFailure == nil)
      model.endPile(failing: "Pile cause.")
      #expect(model.unacknowledgedFailure == "Pile cause.")
    }
  }

#endif
