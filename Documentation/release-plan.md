# macOS App Store release plan

Last reviewed: 2026-10-10

This document defines the product, security, validation, and distribution gates
for the Swift macOS RefineID release. [TASKS.md](../TASKS.md) is the
checkable execution list. If the two documents disagree, this plan controls until
the disagreement is resolved in a reviewed change.

The executable human and automation procedure is the
[macOS App Store release runbook](release-runbook.md). The plan defines what
must be true; the runbook defines how an approved release operator proves and
executes it.

This document's iOS and NFC exclusions apply only to the macOS artifact. They
must not be applied to iPhone: built-in NFC is a required production transport
in its TestFlight and App Store builds. Its scope is controlled by
`Documentation/ios-product-plan.md` and
`Documentation/card-transports.md`.

## Release objective

Ship a small, trustworthy macOS App Store product named **RefineID**.

The macOS release supports contact USB card readers, card management, and
in-app document signing. It embeds the CryptoTokenKit smart-card extension and
the RefineID Safari Web eID extension. Safari is the browser in scope for the
first Mac App Store release. The development installer registers Chrome and
Firefox separately. The Store and TestFlight installation flows use the bundled
Safari extension.

The first candidate goes to internal TestFlight for clean-install testing.
After that check passes, submit the same build for external TestFlight review.
Public App Store submission is a separate release action. The App Store and
TestFlight are the main distribution channels. Xcode Cloud comes later, and
the notarized DMG and Homebrew cask are produced on request. iOS scope is set
by the [iOS product plan](ios-product-plan.md).

On a clean Mac, insert a supported card in a USB reader and check its identity
and retry state in RefineID. Finnish cardholders can authenticate through a
compatible CryptoTokenKit client. For Estonian Web eID, enable the RefineID
extension in Safari and use an EstEID 2025 card to sign in at Eesti.ee. Use
external testing to collect real-card results for EstEID 2018 and additional
readers.

## Product

### Included

- A sandboxed, native Swift macOS application.
- A native Swift CryptoTokenKit smart-card token extension embedded in the app.
- Contact card reading through an attached reader.
- Card activation for factory-fresh cards.
- Virtual ID Card demonstration mode, entered from the View menu, enabling App Reviewers to exercise all card management and signing flows without physical hardware.
- Supported-card, reader, extension, and application version status.
- Display of PIN1, PIN2, and PUK attempts remaining.
- Publication of the card's PIN1 authentication identity to macOS for TLS
  clients.
- Estonian card authentication through RefineID's bundled Safari Web eID
  extension, with EstEID 2025 as the initial real-card acceptance profile.
- PIN1-gated authentication signatures for the explicitly supported card and
  key profiles.
- A memory-only, card-bound PIN1 convenience cache.
- Card management in the app: card activation, PIN1/PIN2 changes, and PUK
  unblock, each behind the same side-effect-free retry floor as
  authentication.
- PIN2 qualified-signature support for explicit in-app document signing,
  gated behind a per-signature PIN2 prompt with no cache. (PIN2 identities
  are excluded from WebKit/browser client certificate evaluation).
- Clear no-card, unsupported-card, low-retry, locked-card, and uncertain-state
  guidance in English, Estonian, Finnish, and Swedish.

### Excluded

- SCS loopback signing service, certificate trust setup, and settings.
- The time-stamp authority settings pane and the visible PDF signature
  stamp: macOS signatures are electronic and invisible, and the authority
  is the shipped qualified Sectigo service.
- Signed document verification UI, Finder document-viewer role
  (`CFBundleDocumentTypes`), and BDOC container UTI (`ee.ria.bdoc`):
  macOS signs documents and saves `.pdf` and `.asice` outputs, while iOS
  retains document verification.
- The remote card over RAPP: pairing, the remote-use switch, remote
  signing, the remote-card extension, Bluetooth, and the local-network
  and Bonjour declarations.
- Contactless reading on a reader's antenna: CAN entry, the access
  number, the card-ask watch, and the slot prompt. An unreadable card
  shows the generic card state.
- Any listening socket: the Mac never accepts a connection, so no build
  carries the network-server entitlement.

- The `refineid` command line tool or any command line installer.
- Rust libraries, Rust runtime code, helper executables, daemons, or privileged
  helpers in the App Store artifact.
- Stored handwritten-signature display.
- Chrome and Firefox Web eID registration, browser shells, Internet relays,
  macOS NFC, telemetry, analytics, accounts, and cloud services.

### Remote card

RAPP stays out of the macOS MVP: no pairing, no remote-use switch,
no remote signing, and no remote-card extension. It ships on macOS as
the requester in a later release, which is the flag, the Mac app's
Bluetooth entitlement, and the `!os(macOS)` gate lifted off `CardCore`'s
Bluetooth-driven types; until then the requester's Mac code stays unbuilt,
and the independent RAPP security review gates the iPhone work, not this
candidate. SCS remains implemented for future qualification.

### Release evidence reconciliation

The September 10 checklist predates recorded cross-platform qualification,
the Mac screenshot pipeline, and the completed SCS work. Established behavior
and earlier owner-observed hardware verification remain valid evidence; an
unchecked historical task is not proof of an unfinished feature.

[TASKS.md](../TASKS.md#remaining-macos-release-decisions-and-checks) now separates
candidate checks from established implementation. The remaining work is an
exact-candidate archive inspection, focused regression verification based on
changed paths, review of current store assets and accessibility evidence, and
verification that SCS remains inaccessible even with saved preferences. No blanket repeat of the complete
hardware or interoperability matrix is required by this reconciliation.

Established evidence includes the Mac screenshot pipeline in
[App Store screenshots](app-store-screenshots.md), the macOS Virtual ID Card
and its UI test suites, retry-policy unit tests, RAPP lifecycle/conformance tests,
and the [September 11 cross-platform qualification decision](decisions.md#2026-09-11-6-digit-pairing-standard-cross-platform-qualification-and-macos-store-gates).
Earlier owner-observed physical testing is recorded in
[the August 16 release](releases/26.8.16.md). These sources establish implemented
capabilities and recorded observations; they do not assert that every current
accessibility state or every credential path has a retained test result.

Blocked PINs remain eligible for recovery using an eligible PUK, as confirmed by
the release owner on September 27. This is established policy, not an open gate.

### Delivery sequence

| Milestone | Outcome |
| --- | --- |
| M4 - Candidate evidence | Inspect the exact release-manager candidate, review changed paths and existing evidence, and resolve identified policy or verification gaps. |
| M5 - TestFlight | Use one inspected build for internal testing and, after clean-install acceptance, external TestFlight review and testing. Record feedback for the exact build. |
| M6 - App Store | Submit the tested candidate with reviewed metadata; release automatically on approval under the standing owner policy. |

## Architecture

The macOS archive embeds the local smart-card token extension and the
Safari Web eID extension.

```text
RefineID.app
|-- Contents/MacOS/RefineID
|-- Contents/PlugIns/RefineIDTokenExtension.appex
|-- Contents/PlugIns/RefineIDSafariExtension.appex
`-- Contents/Resources/...
```

The app is a network client only, for timestamps, revocation material,
and the EU trusted lists signing uses to validate timestamp tokens;
the direct-reader extension has no network access at all.

The repository keeps a stable Xcode project or workspace in version control.
It must not depend on a project generator during Xcode Cloud onboarding or
release builds.

The Swift implementation follows the protocol specification and formal model.

### Retry floor

On a reader field with enough time, immediately before a CTK PIN-bearing
command, obtain the retry state of the credential that command will spend
without sending a credential. Perform the check and credential command in one
exclusive card transaction. Authentication reads PIN1 only. It never reads PIN2
or PUK; those counters belong to qualified-signature and recovery operations
and remain available to the explicit status display.

The system-driven iPhone NFC field is the measured exception. Its deadline does
not leave room for a diagnostic APDU before VERIFY and the signature, so it uses
only the PIN1 the holder explicitly stored. A confirmed rejection immediately
revokes that automatic identity. It still never probes PIN2 or PUK.

- Two or more attempts remaining (within the card profile's retry limit):
  the CTK operation may proceed.
- One attempt remaining (the last try): refuse before prompting for or
  sending the PIN.
- Zero attempts remaining: report the credential as blocked and allow PUK
  recovery. A blocked PIN cannot spend another PIN attempt; its blocked
  state (or any PIN1/PIN2 try count) must not prevent an unblock
  operation using an eligible PUK.
- Missing, malformed, stale, out-of-range, or unreadable retry state:
  reject attempt to talk to card.
- The PUK, before a reset or an activation that presents it, and a preset
  activation PIN before the change that presents it: refuse at one
  attempt remaining (the last try) and at unreadable state; at zero or
  blocked, send the command and let the card answer. It spends nothing,
  and the software cannot tell a PUK from an activation PIN in the
  holder's hand.
- CTK has no expert override.

If a wrong PIN1 sent at three attempts leaves two attempts, clear positive PIN1
state and refuse every later authentication operation. CTK must never consume
the last attempt and never sends PIN1 when only one or two attempts remain.
Read-only status and certificate inspection remain available when safe.

### Accepted PIN1 memory

A PIN1 may be held as accepted only after the card has accepted it and only
when the counter read before VERIFY is at its full allowance or reports
verified. The token extension holds one value per card in one zeroizing
process store, keyed by the complete chip serial (never by the CryptoTokenKit
token instance ID): a candidate the holder typed before the phone's field
opened, or a PIN the card accepted. On a reader the value dies with the token
-- card removal or reader disconnection -- and on a counter that is no longer
at its full allowance or a counter read that fails. On the phone's field it
outlives each short-lived token and dies on rejection, revocation, a counter
that is no longer at its full allowance, or a counter read that fails. There
is no timer. Every reader and field signature obtains fresh PIN1 retry state
before VERIFY PIN1; the memory removes repeated user entry, not card
verification. PIN2 and PUK never enter this memory.

No PIN is ever written to storage on any device: PIN1 is asked for once and
held only in memory, and PIN2 is asked for every signature or batch (RAPP
v26.11.8 section 11 item 2). The first confirmed PIN1 rejection clears that
card's accepted PIN memory and nothing else; the card the phone holds stays
added. Transport, PACE, signature, and TLS failures do not revoke identity
state.

## User experience

The clean-machine trust story is part of this experience. The Store app neither
uses administrator authorization nor silently modifies system trust settings.

The application uses native SwiftUI and AppKit only where SwiftUI does not expose
the required macOS behavior. It supports keyboard navigation, VoiceOver,
increased contrast, reduced motion, text scaling where applicable, and clear
focus and error states. The icon follows the current Apple Human Interface
Guidelines and is built from owned source artwork.

### Calendar versioning

- **Version (`CFBundleShortVersionString`):** `YY.M.D` of the release day in
  UTC, without zero padding, for example `26.7.23`.
  Apple accepts at most three period-separated integers, so the year owns the
  first component and at most one App Store release ships per day.
- **Build number (`CFBundleVersion`):** the UTC time of day at which the
  build was cut as HHMM: hour times one hundred plus the minute, without zero
  padding. `1300` means 13:00; `935` means 09:35; `5` means 00:05. At most
  one build per minute. UTC, not local time: local time repeats an hour at
  the autumn daylight-saving fall-back and depends on the build machine's
  zone, either of which could make a build number collide or decrease. Build
  numbers increase strictly within a day. Build numbers restart
  each day, which is valid because App Store Connect requires build-number
  uniqueness only within one version string and the version changes daily.
- TestFlight and App Store Connect display the pair as `26.7.23 (1300)`.

The release manager owns candidate archiving, inspection, export, and upload. The repository contains no certificate
private keys, provisioning profiles, API keys, or Apple account credentials.
Secret environment values, if ever required, are redacted in Xcode Cloud.

## Apple references

- [CryptoTokenKit](https://developer.apple.com/documentation/cryptotokenkit)
- [`TKSmartCardTokenDriver`](https://developer.apple.com/documentation/cryptotokenkit/tksmartcardtokendriver)
- [Creating a smart-card app extension](https://developer.apple.com/documentation/cryptotokenkit/authenticating-users-with-a-cryptographic-token)
- [Smart-card entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.smartcard)
- [Protecting user data with App Sandbox](https://developer.apple.com/documentation/security/protecting-user-data-with-app-sandbox)
- [Configuring macOS App Sandbox](https://developer.apple.com/documentation/xcode/configuring-the-macos-app-sandbox)
- [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)
- [Setting up Xcode Cloud](https://developer.apple.com/documentation/xcode/setting-up-your-project-to-use-xcode-cloud)
- [Xcode Cloud workflow reference](https://developer.apple.com/documentation/xcode/xcode-cloud-workflow-reference)
- [Writing Xcode Cloud custom build scripts](https://developer.apple.com/documentation/xcode/writing-custom-build-scripts)
- [TestFlight overview](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/)
- [Preparing hardware-dependent apps for App Review](https://developer.apple.com/app-store/review/)
- [Managing App Store privacy information](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy)
- [Privacy manifest files](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files)
- [Apple app-icon guidance](https://developer.apple.com/design/human-interface-guidelines/app-icons)
- [Performing accessibility audits](https://developer.apple.com/documentation/accessibility/performing-accessibility-audits-for-your-app)
- [Accessibility Nutrition Labels](https://developer.apple.com/help/app-store-connect/manage-app-accessibility/manage-accessibility-nutrition-labels/)
