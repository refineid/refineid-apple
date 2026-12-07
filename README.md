# RefineID for Apple platforms

RefineID makes Finnish (FINEID) and Estonian (EstEID 2018 and 2025) national
identity cards usable through Apple platform security frameworks.

## App Store

Available on the [Apple App Store](https://apps.apple.com/fi/app/refineid/id6796444289).

## Capabilities

### macOS

- Contact USB smart-card readers for CryptoTokenKit authentication, card
  activation, PIN management (PIN 1, PIN 2, PUK unblock), and local PDF
  (PAdES) and container (ASiC-E) signing.
- Bundled Safari Web eID extension for Estonian ID card authentication
  (development installs also register Chrome and Firefox Web eID).

### iPhone and iPad

- Built-in NFC on iPhone and USB-C smart-card readers for CryptoTokenKit
  authentication, Safari Web eID, card activation, PIN management, document
  signing (including visible PDF stamps and a configurable timestamp
  authority), signed document verification, and RAPP remote-card use.
- The App Store build currently targets iPhone (iPad ships in a later
  release; see the [iOS product plan](Documentation/ios-product-plan.md)).

### Architecture

The card and RAPP engines are pure-Swift implementations in
[CardCore](CardCore/Package.swift), verified against conformance vectors
shared with `refineid-core` (the Apple apps do not bind to Rust). Platform
build flags are defined in [Features.xcconfig](Config/Features.xcconfig) and
[feature-gates.md](Documentation/feature-gates.md). Design details live in:

- [macOS](Documentation/design/macos.md)
- [iOS](Documentation/design/ios.md)
- [Document verification](Documentation/design/document-verification.md)
- [PIN codes and credentials](Documentation/design/pin-and-credentials.md)
- [Card transports](Documentation/card-transports.md)

## Development

Requires macOS 26 and an Xcode toolchain supporting Swift 6.4 (matching
[CardCore](CardCore/Package.swift) and
[PKCS11Bridge](PKCS11Bridge/Package.swift)), plus an iPhone simulator runtime
for cross-platform tests. Full quality gates also use Python 3, SwiftLint,
and JDK 17+ for DSS signature validation.

Enable the tracked git hooks once per clone:

```sh
git config core.hooksPath Scripts/githooks
```

Run Swift package tests directly:

```sh
swift test --package-path CardCore
swift test --package-path PKCS11Bridge
```

See [testing-strategy.md](Documentation/testing-strategy.md) for
`Scripts/test.py` gates and the separate UI-test workflow.

Signed builds and development installs go through the
[release manager](Scripts/apple-app-store-connect-release-manager.swift):

```sh
Scripts/apple-app-store-connect-release-manager.swift install-devices
Scripts/apple-app-store-connect-release-manager.swift install-macos
Scripts/apple-app-store-connect-release-manager.swift install-ios
```

See [release-runbook.md](Documentation/release-runbook.md) for credentials,
candidate inspection, and distribution.
