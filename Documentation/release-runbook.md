# macOS App Store release runbook

This is the operational procedure for producing, testing, submitting, and
releasing RefineID for macOS through the App Store. It is written for a human
release operator or an automation agent.

The policy and product gates remain in [release-plan.md](release-plan.md) and
[`TASKS.md`](../TASKS.md). If this runbook conflicts with either, stop and
resolve the conflict before releasing.

## What counts as a release

There are three different artifacts. Do not confuse them.

| Artifact | Command | Purpose |
| --- | --- | --- |
| Local macOS build | `Scripts/apple-app-store-connect-release-manager.swift install-macos --configuration Release` | Install an optimized development-signed build on this Mac. |
| App Store candidate | `Scripts/apple-app-store-connect-release-manager.swift candidate macos --upload` | Archive, inspect, export, and upload the production candidate to App Store Connect. |
| Direct download | `Scripts/macos-notarized-dmg-builder.swift --configuration Release` | Build a Developer ID–signed, notarized, and stapled macOS DMG for direct distribution (separate from the App Store path). |

The App Store candidate uses the `TestFlight` configuration, not `Release`.
`TestFlight` excludes diagnostics and is inspected before export. A local
`Release` build is useful for development, but it is not release evidence and
must not be uploaded or described as an App Store production artifact.

App Store distribution does not use `notarytool` or `stapler`. Apple performs
the Store trust and distribution processing.

## Direct Developer ID distribution

`Scripts/macos-notarized-dmg-builder.swift` is the direct-download path. It is
separate from `Scripts/apple-app-store-connect-release-manager.swift` and does
not upload to App Store Connect.

It builds the macOS app, signs nested components inside out with a Developer ID
Application identity, packages a DMG named
`RefineID-v<MARKETING_VERSION>-<CURRENT_PROJECT_VERSION>-dev.dmg` (both numbers
from `Version.xcconfig`), signs the disk image itself, notarizes it with
`notarytool` using a keychain profile (default `RefineID-notary`), staples and
validates the ticket, assesses the artifact with Gatekeeper, and writes
checksums next to the DMG.

The build's input is the annotated release tag, not the clock. Stamp
`Version.xcconfig` with the release's version and build number, commit it, tag
the reviewed commit, and build that tag:

```sh
git tag -a v26.11.16-1026-dev -m 'RefineID 26.11.16 (1026), dev'
swift Scripts/macos-notarized-dmg-builder.swift --configuration Release \
    --tag v26.11.16-1026-dev
```

The builder refuses a dirty tree, a tag that does not point at `HEAD`, a
lightweight tag, and a `--tag` that is not
`v<MARKETING_VERSION>-<CURRENT_PROJECT_VERSION>-dev`. It stamps the tag and
full commit into the app as `RefineIDBuildSource`, and the file name carries
the same tag, so the artifact states where it came from.

`dev` is the channel of this path. An App Store artifact is a different build
of the same commit, uploaded as a beta or a release candidate; this path never
produces one, and a `-prod` or `-beta` tag is refused here. A tag is built
once: rebuilding it makes another notarized image under the same name, so cut a
new tag instead.

Publish the verified DMG with `script/publish-macos-dmg.sh` in
`refineid-release`. It takes the image path alone, reads the tag and commit out
of the image, confirms the tag still points at that commit in this repository,
and replaces the published copy on bob.refineid.fi; publication is a separate
step from building.

Details that matter when running it:

- The DMG holds `RefineID.app` and an `Applications` link, so installing is a
drag onto `/Applications` and removing the app is a delete from there.
- The build is arm64 only. There is no universal or Intel artifact.
- The builder signs the disk image itself, not only the app inside it, so
  Gatekeeper accepts a downloaded DMG before it is mounted
  (`spctl -a -t open --context context:primary-signature`). The image signature
  must precede notarization, because stapling writes the ticket into the image
  and signing afterwards would replace the signature and discard the ticket.
  The builder reads the signature's `TeamIdentifier` back and stops if the image
  is not signed under `DEVELOPMENT_TEAM`, then fails the run unless Gatekeeper
  accepts the stapled image.
- A successful run leaves only the newest DMG and its checksum in the output
  directory and removes the older artifacts there, so the file beside the newest
  one is never an image a later run already superseded.
- The signing team comes from `DEVELOPMENT_TEAM` in `Version.xcconfig`, so the
  build signs under the team the checkout declares. `--team-id` overrides it,
  and an empty value is rejected before any build or signing work.
- A cached app under `build/macos-notarized-dmg-deriveddata` is reused only
  while no build input is newer than the build stamp recorded by the last
  successful build (`build-input-stamp` in that directory); otherwise the
  builder rebuilds. `--force-rebuild` rebuilds unconditionally.
- An existing DMG of the same name is never replaced silently. The builder
  stops and asks for `--overwrite`, because the name already identifies a
  published artifact.
- Notarization credentials are an App Store Connect API key (`.p8` with Key ID
  and Issuer ID) stored in a `notarytool` keychain profile. No Apple ID or
  app-specific password is used.
- The direct-download build reuses the App Store entitlement templates with the
  team prefix resolved, so the signed app carries the same capabilities as the
  Store build. The entitlements go on the executables and on the bundles,
  because signing a bundle re-signs its main executable; the builder then reads
  them back and fails if the app or the extension lost them.
- This path commits the stamp it built from (`Version.xcconfig` and
  `PKCS11Bridge/Sources/PKCS11Bridge/ModuleVersion.swift`). App Store installs
  continue to stamp and restore `Version.xcconfig`, so no other stamp reaches a
  commit. Record the version and UTC time of a published DMG when uploading it.

## Authoritative entry points

- `Scripts/apple-app-store-connect-release-manager.swift` is the public release
  CLI for App Store work and owns App Store signing, archiving, export,
  installation, and version stamps. Release shell entry points are not
  supported.
- `Scripts/macos-notarized-dmg-builder.swift` is the public release CLI for the
  direct-download DMG only: Developer ID signing, notarization, stapling, and
  checksums. It never contacts App Store Connect. Its separate signing path is
  the owner's decision for direct distribution.
- Its `candidate` command owns archive, inspection, export, and optional upload.
- Its `inspect-archive` command is the executable archive gate. `candidate`
  always invokes it before export.
- `Scripts/apple-app-store-connect-release-manager.swift` owns App Store
  Connect metadata, tester distribution, build attachment, and review
  submission.
- `Metadata/appstore.json` owns reviewed App Store metadata.
- `Documentation/app-store-review-notes.md` explains the hardware-dependent
  product to App Review.
- `Documentation/export-compliance.md` records the export-compliance position.

Do not replace the release script with raw `xcodebuild`, Xcode Organizer, or a
handwritten sequence. Doing so can skip archive inspection, use the wrong
configuration, retain diagnostics, or publish mismatched app and extension
versions.

## Actions that require release-owner approval

Stop immediately before each of these actions unless the release owner has
explicitly approved that exact action and candidate:

- Uploading a build to App Store Connect.
- Distributing a build to a TestFlight group.
- Creating a `dev`, `beta`, `rc`, or final release tag.
- Attaching a build to an App Store version.
- Submitting a version to App Review.

Approval for one action does not authorize later actions. In particular,
approval to upload does not authorize submission. Approval to submit does
authorize the public release: versions release automatically on App Review
approval (owner decision 2026-08-22, first applied by 26.8.21).

Never display, copy into a report, commit, or transmit an App Store Connect
private key. Check only whether the expected key file exists.

## Preconditions

Before cutting a candidate, confirm all of the following:

- The intended source commit is reviewed and the working tree is clean.
- The release gates applicable to this candidate in `TASKS.md` are complete.
- Required real-card testing is recorded against the exact source candidate.
- No test deliberately risks a card's last PIN or PUK attempt.
- Apple Developer Program membership and App Store agreements are current.
- Xcode has access to team `4ZJC3SFJR2` and can manage provisioning updates.
- The macOS App Store record and bundle identifiers already exist.
- Public metadata and review notes are reviewed in the repository.
- Export-compliance answers and any required documentation are current.
- A release owner has named the intended channel: internal, beta, or release
  candidate.

The release script refuses a dirty tree. Do not work around that check. A
release must identify an exact commit that can be reproduced and reviewed.

## App Store Connect credentials

Uploading and App Store Connect management use an API key created under App
Store Connect > Integrations > Keys.

The machine-local environment file may define:

```sh
ASC_KEY_ID=<key-id>
ASC_ISSUER_ID=<issuer-uuid>
```

Its path is:

```text
~/.appstoreconnect/env
```

The private key must be at:

```text
~/.appstoreconnect/private_keys/AuthKey_<key-id>.p8
```

These files are machine-owned secrets and must never enter the repository.

## 1. Inspect App Store Connect without changing it

Use the release manager to understand the current state before choosing a
version or build:

```sh
Scripts/apple-app-store-connect-release-manager.swift state
Scripts/apple-app-store-connect-release-manager.swift builds macos
Scripts/apple-app-store-connect-release-manager.swift submissions
```

The release version is `YY.M.D` in UTC. The build number is the UTC time of
day `hour * 100 + minute`. Capture the version and build printed by the
release script and use that exact pair for every later command. Do not
recompute it after the clock enters another minute.

App Store Connect will not accept the same build number twice for one version.
If the intended pair already exists, do not upload another artifact with that
pair and do not invent a manual number outside the documented policy.

## 2. Produce an archive without uploading

This is the safe rehearsal and archive gate:

```sh
Scripts/apple-app-store-connect-release-manager.swift candidate macos
```

The command must:

1. Confirm the working tree is clean.
2. Compute the UTC version and build.
3. Record the source commit in its output.
4. Archive with the `TestFlight` configuration.
5. Pass the Swift manager's built-in `inspect-archive` gates.
6. Export to `build/testflight/export-macos`.

The inspected archive is:

```text
build/testflight/RefineID-macos.xcarchive
```

Do not manually stamp `Version.xcconfig` before this workflow. The release
script supplies `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` to the
archive without dirtying the source tree. The release manager's `stamp`
command serves separate module-version work; it is not a substitute
for the App Store candidate command.

If inspection fails, stop. Fix the source or release configuration, review the
change, commit it, and start again from a clean tree. Never bypass or weaken an
archive check to make a release continue.

## 3. Upload the macOS candidate

After explicit upload approval, run:

```sh
Scripts/apple-app-store-connect-release-manager.swift candidate macos --upload
```

This repeats archive and inspection before exporting with destination
`upload`. Record these values from its final output:

- Version.
- Build number.
- Source commit.
- Archive inspection result.
- Upload completion result.

An upload is immutable. If the artifact is wrong, fix the source and upload a
new, higher build. Never claim that an existing App Store Connect build was
replaced.

App Store Connect processes uploads asynchronously. Do not use an arbitrary
sleep as evidence that processing completed. Query the actual build state:

```sh
Scripts/apple-app-store-connect-release-manager.swift builds macos
```

Continue only when App Store Connect reports the exact uploaded build as ready
for the intended next action.

## 4. Distribute through TestFlight

### macOS scope

The Mac candidate supports local card authentication, activation, PIN
management, and in-app document signing over a USB card reader. The archive
embeds the local token extension and the RefineID Safari extension. Safari is
the browser in scope for Web eID. Chrome and Firefox registration belongs to
the development installer. The archive inspector checks the embedded
extensions and their entitlements.

The Mac configurations in `Config/Features.xcconfig` disable SCS and remote
card use. The Mac candidate has the expected client entitlements and omits the
network server, Bluetooth, and local-network declarations. Verify that saved
preferences cannot enable SCS or remote card use. iOS scope follows the
[iOS product plan](ios-product-plan.md).

### Internal and external testing

Upload one standard TestFlight candidate. Use the internal group for the
clean-install check. Once it passes, use the same build identifier to submit
the build for external TestFlight review. After Apple approves it, use the
external group to collect EstEID 2018 and additional USB reader coverage.

### Screenshot visibility

TestFlight invitation screenshots come from the latest approved App Store
version in **Ready for Distribution**, when **TestFlight > Test Information >
Invitation Experience > App Information** is enabled. Uploading screenshots
with the release manager changes the named App Store version's assets;
it does not attach screenshots to a beta build. Screenshots in **Prepare for
Submission** and uploading or distributing a new beta build do not replace
invitation screenshots. The new App Store version must reach **Ready for
Distribution** to become the source. To hide the existing invitation screenshots
and category, deselect **App Information**.

Verify the source version's state, platform, and localization in App Store
Connect before comparing invitation images. Apple documents the source-version
rule, but does not specify a refresh delay or promise immediate propagation to
cached invitations. See
[apple_testflight_information](references.md#apple_testflight_information).

For App Store screenshot inspection, open **View All Sizes in Media Manager**
and select the uploaded source display size. Apple automatically scales larger
screenshots for smaller displays. A panel labelled **Using 6.9" Display** is
using that larger set. Faded thumbnails and disabled upload/delete controls
were observed in an inherited 6.5-inch panel; that appearance is an interface
observation, not evidence that the uploaded files are faded. Inspect the source
images to verify their quality. Apple documents scaling, not that visual
interface treatment. See
[apple_screenshot_upload](references.md#apple_screenshot_upload).


After explicit approval for the named tester group:

```sh
Scripts/apple-app-store-connect-release-manager.swift distribute macos <group> <build-id>
```

The command first sets the build's TestFlight **What to Test** in every
locale from `whatToTest` in `Metadata/appstore.json`, the platform's own
text. The notes are mandatory and written for one version:
`whatToTestVersion` names it, and the command refuses a build of another
version, or a locale without the platform's text, before the build reaches
any group. Write and review the notes with each new version, then set
`whatToTestVersion` to it.

Use the exact uploaded build identifier. Internal distribution does not submit
beta review, and TestFlight distribution does not attach an App Store build.
An internal group with access to all builds takes every processed build by
itself, and the command says so instead of adding it. App Store Connect keeps
one build of a version in beta review at a time: while another is in review,
the command adds the build to the external group, says so, and the build is
submitted by running the same command again once that review ends.

Test the exact uploaded build. At minimum, retain evidence for:

- Installation and first launch on a clean Mac.
- Enable the RefineID extension in Safari and complete an Eesti.ee login with
  a real EstEID 2025 card in a USB reader. Verify that cancelling the prompt
  ends that request and removing the card prevents further authentication.
- Upgrade from the previous public build.
- Removal and driver disappearance.
- Apple Silicon and Intel when both remain supported.
- Reader insertion, removal, contention, sleep, wake, extension restart, app
  restart, and Mac restart.
- Activated-card identity publication and signing.
- Absence of SCS on fresh installs and upgrades with saved preferences.
- Factory-fresh card detection without activation unless that specific test is
  separately approved.
- Retry counters before and after any credential operation.
- The absence of diagnostics, unexpected entitlements, secrets, and personal
  information in retained evidence.

Do not substitute a locally installed `Release` build for TestFlight evidence.

## 5. Prepare the App Store version

Let `VERSION` and `BUILD` be the exact pair printed during upload. After
approval for each mutating step, use:

```sh
Scripts/apple-app-store-connect-release-manager.swift ensure-version macos "$VERSION"
Scripts/apple-app-store-connect-release-manager.swift metadata macos "$VERSION"
Scripts/apple-app-store-connect-release-manager.swift app-info
Scripts/apple-app-store-connect-release-manager.swift review-contact macos "$VERSION"
# Generate/refresh screenshots if needed:
# Scripts/apple-app-store-connect-release-manager.swift capture-screenshots
Scripts/apple-app-store-connect-release-manager.swift screenshots macos "$VERSION"
Scripts/apple-app-store-connect-release-manager.swift beta-info
Scripts/apple-app-store-connect-release-manager.swift age-rating
Scripts/apple-app-store-connect-release-manager.swift export-compliance macos
Scripts/apple-app-store-connect-release-manager.swift pricing
Scripts/apple-app-store-connect-release-manager.swift attach-build macos "$VERSION" "$BUILD"
Scripts/apple-app-store-connect-release-manager.swift version macos "$VERSION"
```

`prune-assets` removes what the app's asset library no longer shows: the
placements that point at a version the store has replaced, then the images and
videos those leave unplaced, which is where the library grows without limit.
A rejected version keeps its placements because it is resubmitted, and a
version the store shows, has in review, holds on preorder or is rolling out in
phases is never touched. An image is deleted only once no placement uses it and
only when it has finished uploading, and a refusal from the store is printed
rather than retried. `prune-assets --dry-run` prints the same targets, though
only a real run learns which of them the store allows. `asset-library` lists
every asset and marks each placement as `shown` or `replaced`, which is the
keep rule itself. Pruning is a separate step from `screenshots`, so a cleanup
cannot fail an upload that already succeeded.

`version` prints the version identifier, its state, and the number, processing
state and identifier of the build attached to it. Read the release record from
that output rather than from an ad-hoc API query. `app-info` sets the store
name from the top-level `name` in `Metadata/appstore.json`; the name ships
with the version under preparation.

Review App Store Connect after these commands. Confirm the exact build,
localizations, screenshots, privacy information, age rating, pricing,
availability, export compliance, and review contact. An API call succeeding is
not evidence that the resulting public presentation is correct.

## 6. Submit for review

Before submission, confirm:

- The attached build is the exact TestFlight-tested candidate, smoke-checked
  on hardware for every path changed since the last verification.
- All required metadata is complete and reviewed: the localized screenshots,
  `Metadata/appstore.json`, the reviewer instructions and the human-approved
  What's New.
- Review notes explain the CryptoTokenKit extension and hardware requirements.
- Screenshots contain only synthetic or approved redacted data.
- The release owner has explicitly approved App Review submission.

Then submit:

```sh
Scripts/apple-app-store-connect-release-manager.swift submit macos "$VERSION"
```

Record the submission identifier and resulting state:

```sh
Scripts/apple-app-store-connect-release-manager.swift submissions
Scripts/apple-app-store-connect-release-manager.swift state
```

If submission fails or creates an empty submission container, do not improvise
with undocumented API calls. The release manager identifies cases that must be
cleaned up in the App Store Connect web interface.

## 7. Approve and release

Versions release automatically on App Review approval (owner decision
2026-08-22): submitting to review is the last human gate. After approval:

1. Confirm the released build matches the recorded source commit, version,
   build, and hardware evidence.
2. Create the release tag as part of this recording. The step 6
   submission approval covers the tag: approving the release approves
   tagging it, so no second approval is asked. Tag annotated, naming
   the channel and the build it was cut from:
   `v<MARKETING_VERSION>-beta.<CURRENT_PROJECT_VERSION>` for the TestFlight
   candidate (`v26.11.20-beta.658`) and `v<MARKETING_VERSION>` for the App
   Store release. Annotated only; the message names the app, version and
   build. Push the tag from a checkout sitting on the tagged commit:
   the push gate refuses a tag pushed from anywhere else. A detached
   worktree serves once and is removed afterwards:

   ```sh
   git tag -a <tag> <commit> -m "<app> <version> (<build>)"
   git worktree add --detach ../wt/refineid-apple-tag-<version> <commit>
   git -C ../wt/refineid-apple-tag-<version> push origin <tag>
   git worktree remove ../wt/refineid-apple-tag-<version>
   ```

   Do not use `stamp --tag`; its current tag command is for the iOS
   channel naming scheme.
3. Record the release outcome and UTC time in `Documentation/releases/`.
4. Monitor review messages, crash reports, TestFlight/App Store feedback, and
   security reports.

If a submitted build must not ship, remove it from review before approval.
If a defect is found after public release, do not replace the shipped binary:
cut a new reviewed version and follow this runbook again.

## Local Release installation

For an optimized build installed only on the current development Mac:

```sh
Scripts/apple-app-store-connect-release-manager.swift install-macos --configuration Release
Scripts/apple-app-store-connect-release-manager.swift install-macos --check
```

The install command stamps the current UTC version/build for its build, verifies the
signature, installs only under `/Applications`, and manages competing local
CryptoTokenKit bundle registrations. Do not replace it with raw `xcodebuild`
and a manual copy.

This local build is normally Apple Development signed. Call it a "local
Release build", not a notarized build, App Store candidate, or production
distribution.

## Release evidence record

Retain a release record containing at least:

```text
Platform: macOS
Channel: internal | beta | rc | App Store
Source commit:
Version:
Build:
UTC cut time:
Archive path or Xcode Cloud build:
Archive inspection result:
App Store Connect build identifier and processing state:
TestFlight group and validation result:
Hardware evidence reference:
Metadata revision:
Export-compliance evidence reference:
Approver for upload:
Approver for submission:
Review submission identifier:
Approval result:
Approver for public release:
Public release UTC time:
Known limitations or rollback decision:
```

Never put credentials, PINs, PUKs, cardholder data, private certificates, or
App Store Connect private keys in the release record.

## Copyable instruction for an automation agent

Use this wording when delegating a candidate build:

> Follow `Documentation/release-runbook.md` for a macOS App Store candidate.
> Use only the repository's authoritative release scripts. Do not substitute
> raw `xcodebuild`, do not use the local Release install as release evidence,
> and do not activate or mutate a card. Stop for explicit approval immediately
> before upload, TestFlight distribution, tagging, build attachment, App Review
> submission, and public release. Report the source commit, version, build,
> archive inspection result, and App Store Connect state.
