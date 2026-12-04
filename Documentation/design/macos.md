# The Mac app

UI text is quoted in its English source form; the translations are in
`Sources/App/Localizable.xcstrings`.

The Mac app is one window. It says whose card can log in and signs
documents with it. There is no Help menu. The app menu holds About,
which links the site, and Settings. The View menu holds Demo Mode.

## Scope and macOS MVP Architecture

The macOS MVP release delivers local smart card reader support only.

- **Contact card reader only.** The Mac app communicates directly with smart
  cards inserted into connected contact USB/CCID readers via CryptoTokenKit
  (`TokenExtension`). Contactless reader support and CAN entry
  (`FEATURE_CONTACTLESS` in `Config/Features.xcconfig`) are compiled out across
  all macOS configurations for the MVP.
- **Remote Access (RAPP) compiled out.** Remote use (`REFINEID_REMOTE_CARD` in
  `Config/Features.xcconfig`), served over the Remote Authentication & Proxy
  Protocol (RAPP), is compiled out across all macOS configurations (Debug,
  TestFlight, and Release). The Mac embeds no RAPP extension, declares no
  Bluetooth or Bonjour permissions, and never connects to or dials a phone.
  The requester's Mac code - the registry's pairing and session paths, the
  remote-use switch, the quit withdrawal - therefore has no build in any
  configuration. The decisions it makes live in `RappRequester`, which
  builds and is tested on both platforms against doubles.
- **Signature Creation Service (SCS) compiled out.** The loopback HTTPS
  service for browser extensions (`refineid-core/crates/scs`) is out of scope
  and compiled out for the macOS MVP.
- **Signed document verification compiled out.** Document verification UI
  (`FEATURE_DOCUMENT_VERIFICATION` in `Config/Features.xcconfig`) is compiled
  out across all macOS configurations for the MVP; iPhone and iPad retain it,
  and the underlying verifier and trusted-list store stay built and tested on
  both platforms. `Config/RefineID-Store-Info.plist` omits
  `CFBundleDocumentTypes` and `ee.ria.bdoc` so the Mac app claims no Finder
  viewer role for PDFs or signed containers, retaining `org.etsi.asic-e` in
  `UTImportedTypeDeclarations` so the save panel can write `.asice` containers.
- **Outbound network contract.** The Mac carries no network listeners and no
  incoming ports. Outbound network traffic is limited strictly to qualified
  timestamp authority (TSA) requests, certificate revocation checks (OCSP/CRL),
  Authority Information Access (AIA) `caIssuers` certificate fetches, and
  periodic EU Trusted Lists (LOTL) retrieval routed through `SigningNetwork`
  (`PublicEndpointURLSession`) to public IP addresses only — all three required
  by archival signing (`B-LTA`) even with verification gated off, because no CA
  root is shipped and timestamp tokens must chain to an EU-listed TSA. See
  [network-contract.md](network-contract.md).
- **Single application plist.** macOS uses `Config/RefineID-Store-Info.plist`
  across all build configurations.

## Firefox Web eID authentication

The development macOS installer registers `eu.webeid` for the official
Firefox Web eID add-on. If another installation already owns that name,
the installer reports the conflict and preserves the existing registration.
Firefox starts RefineID in native messaging mode and receives the
version handshake over local standard input and output. The host runs
without AppKit and wakes the GUI app when its consent coordinator is absent. For authentication, the
host accepts the official add-on identifier and checks the calling
Firefox process signature. The validated origin and challenge go to
RefineID's local App Group bridge. The app displays the origin, obtains
the holder's consent, and returns the signed authentication response.

The browser controls request creation and cancellation. The native host
reports its version and one result over the browser connection. The app
controls card access and receives the request deadline and cancellation
state. As in the [RAPP STPA loss and hazard record](https://github.com/refineid/refineid-core/blob/main/doc/security/stpa-rapp.md#losses),
a stale or substituted request could use the card without current consent
(H-1), duplicated delivery could repeat an operation (H-2), and a silent
failure could leave the holder unable to log in (H-5). The bridge binds
each request and response to one generated nonce and expires the request.
The app checks cancellation and expiry before the card operation and
aborts the active prompt when notified of a browser disconnect. The host
reports handshake, command, and timeout errors through the Web eID protocol.

## The window

The status window (`StatusView`) is sized to its content. In the macOS MVP,
the window title bar carries no toolbar controls (`REFINEID_REMOTE_CARD` is
gated off). When remote card capability returns in post-MVP builds, the
toolbar holds one control at the right end: the remote-use switch. From the
top, the window shows:

1. The status row, where the app talks to the holder. It shows the
   identity line ("Connect a card reader." when no reader or card is
   present) and, while a card is in this Mac's reader, the PIN codes
   key at its right end. When `FEATURE_DOCUMENT_VERIFICATION` is enabled in post-MVP
   builds, the identity line steps aside while documents are waiting and
   no card can sign, returning with the holder's name as soon as a card
   is ready; in the macOS MVP (`FEATURE_DOCUMENT_VERIFICATION` off), the
   identity line always remains shown unless a signing status message
   replaces it.
   While a document is being signed, the row displays the active step with
   a progress indicator ("Signing document…", "Timestamping…", and so on).
   A failure, in plain words, replaces the step at once and is announced;
   until "OK" is pressed it holds the default action and "Sign…" is
   disabled, so Return cannot sign again unread. After signing, the row
   says what the action left: "Signed and saved." ("Signed and saved 3 documents."
   for a pile) and any notice beside it. The outcome stays briefly and
   then returns to the identity row (or at once when the documents change).
2. The document drop area, with the list of waiting documents. In the
   macOS MVP (`FEATURE_DOCUMENT_VERIFICATION` off), the empty drop area
   is shown only while a card can sign (or while documents are already
   queued); when verification is enabled, it stays open with no card too.
3. The signing configuration, only while a card can sign or a signature is
   in flight: the format and PIN 2.
4. The button bar, centred below every panel: the default "Sign…" while a
   card can sign (preceded by "Verify…" in builds with
   `FEATURE_DOCUMENT_VERIFICATION` enabled). The bar appears only once a
   document is listed: with nothing to act on, no button is shown.

A card waiting to be taken into use replaces these with the activation
form, and the window has no toolbar button while it does: activation is
the one thing to do with the card, in this window only. In builds with
`FEATURE_CONTACTLESS` enabled, a contactless personal card that needs its
access number replaces them with the six-box access number entry.

## Remote use (post-MVP design)

Not in macOS builds: the switch, the pairing, and everything below
compile out behind `REFINEID_REMOTE_CARD`, and the identity row says
"Connect a card reader." where it used to name the switch. The design
stands for the remote card's return.

One toolbar button is the switch for all remote use: Bluetooth and
local-network discovery, sessions with the phone, and the phone's identity
(`RemoteUseSwitch`, `RemoteUseButton`; hierarchy specification §5.2). The
switch is the pairing: it is on while the Mac holds an active pairing, and
turning it off forgets the phone. A click turns it on or off. VoiceOver
reads it as a toggle.

- **Off.** Nothing remote runs, for any reason: no Bonjour browse, no
  Bluetooth scan, no dial, and no phone identity. The app asks macOS for no
  local-network or Bluetooth permission. An operation that the token
  extension hands over is refused. The identity line speaks of this Mac's
  reader only.
- **Turning on.** Turning on is when macOS asks for the permissions. A
  Bluetooth manager asks for Bluetooth. A Bonjour browse asks for the
  local network and runs until macOS allows it. With no phone paired, the
  pairing prompt shows, beside a card reader or not, and the Mac looks
  for phones in pairing mode only while a code is tried: their
  `mode=pairing` records on the network and the RAPP Bluetooth
  peripherals in reach, gathered for 3 seconds and tried the network
  first, so a phone with no network shared with
  the Mac pairs over Bluetooth (RAPP v26.11.8 §4.2). A pairing made over
  Bluetooth dials that phone over Bluetooth first. With a pairing,
  the phone's line returns.
- **Turning off.** The click forgets the pairing (RAPP v26.11.8 §4.6
  item 6). The Mac stores the click first, with the pairings it holds
  (`RemoteUseForgetting`). An open session closes with `pairing_revoked`,
  and the Mac waits at most 1 second for the phone's echo of that close;
  the echo destroys that pairing. Every other pairing, and that one
  without the echo, is stored forgotten and joins the revocation backlog:
  it serves nothing, offers no identity, is never selected, and keeps its
  key only for the close. What the keychain does not let go stays under
  the stored click, which turning on again and the next launch finish
  first; while they cannot, remote use stays off. A second click off while
  the first is still forgetting runs after it, and a quit waits for both.
  A connection still being made closes without a notice. The phone's
  identity is withdrawn at once, without its grace, and scanning for the
  active pairing stops. The click asks for no confirmation. Turning remote
  use on again asks for a new pairing code.
- **The revocation backlog.** While a forgotten pairing waits, the Mac
  browses for its phone's session record and scans passively for RAPP
  Bluetooth peripherals, whatever the switch and the reader are
  (`PersistentTokenRegistry+RevocationBacklog`,
  `RappRevocationBacklogBrowser`, `RappBleAppearanceWatcher`). Each
  appearance opens one session, by the route that appeared: the stream
  when the pairing's session record appears, Bluetooth to that
  peripheral when a RAPP peripheral comes into sight; it tries no other
  route (`RappRevocationNotice`). The session sends the close as its
  first message and waits for the echo; only the echo, or the phone's
  own `pairing_revoked`, destroys the pairing and its key, and a crossing
  close of another reason keeps it. A peripheral counts as in sight
  until 30 seconds pass without its advertisement, so one that stays in
  sight is dialed once. The record is read again right before each
  session: one gone meanwhile sends nothing, and one whose idle expiry
  passed is destroyed untold. Nothing is dialed on a timer, and both
  scans stop once the backlog is empty. A pairing whose
  phone does not appear goes 30 days after its last session, when its
  idle expiry would have passed, and that phone forgets this computer by
  its own idle expiry. Several forgotten pairings may wait at once, beside
  the one active pairing. Pairing another phone forgets the old pairing
  the same way.
- **The last pairing ends.** When the phone forgets this computer
  (`pairing_revoked`) or the pairing expires after 30 days without a
  session, remote use stays on: only the holder's click turns it off. A
  phone that forgot this computer is named in "*phone* forgot this
  computer." above the pairing prompt; an expired pairing leaves the
  pairing prompt alone.
- **Quitting.** Quitting while remote use is on withdraws
  (`QuitWithdrawal`): the session closes with `service_withdrawn` and the
  pairing is kept. The app exits once the close has left, written to the
  stream or acknowledged over Bluetooth, or after 1 second, whichever
  comes first. A quit while a click off is still forgetting waits until
  its pairings are destroyed. Quitting with remote use off and nothing
  being forgotten exits at once.
- **Launch.** Every launch, a start at login included, first finishes a
  click off that did not finish, then expires the pairings that had no
  session for 30 days, then restores remote use on while an active
  pairing remains and off otherwise. It decides once the readers are
  looked at, or after 3 seconds without an answer from them, as if no
  card were in one: a card in this Mac's reader starts remote use
  suspended, and a card seen later suspends it then.
  A launch that restores it on asks for no permission. Sleep leaves
  remote use as it was.
- **Where the pairing lives.** The vault is in the data-protection
  keychain, in the access group the app and its token extensions share.
  The token configuration holds the pair identifier, 16 bytes and nothing
  else, because `ctkd` keeps configuration data in the clear in
  `~/Library/Preferences/com.apple.security.ctkd-db.plist`. The extension
  refuses any other configuration and reads the keys from the vault only
  when it dials the phone itself. Every launch withdraws the configuration
  an earlier run left. The first launch that finds the vault in its group
  also deletes the vault's namespace from the login keychain, private keys
  included, and is done only once every item went; those pairings are not
  carried over, and the holder pairs again.
- **What a pairing's end listens to.** Nothing system-wide: any local
  process can post any name on `DistributedNotificationCenter`, so none of
  this software posts or listens there (a SwiftLint rule holds this). The
  app ends a pairing on the word of its own Noise session. A one-shot
  session's notice travels inside the process and only sends the app to
  the vault, which must answer that the published pairing is gone, and a
  vault that does not answer changes nothing. The extension's own session
  removes the pairing from the shared vault; the app acts on that the next
  time it reads the pairings.

A card in this Mac's own reader suspends remote use while it is there
(see below).

The button's symbol shows the state:

| State | Symbol | Color |
|---|---|---|
| Off | `key.radiowaves.forward.slash` | secondary |
| On, no session with the phone | `key.radiowaves.forward` | secondary |
| On, a session with the phone open | `key.radiowaves.forward` | green |
| On, blocked: this Mac's Bluetooth is off or not allowed, or the local network is not allowed | `key.radiowaves.forward` | orange |
| A card in this Mac's reader | `key.2.on.ring.fill`, one key for each PIN | primary |

While a card is in this Mac's reader the button opens the PIN codes window
instead, under the name "PIN Codes", and the two keys tell the holder
the card is here. With two or more cards it opens the window for the
chosen card, and is disabled while none is chosen. When the card leaves, the button is the switch again,
as it was before the card came.

An open session shows as connected even while something else is blocked.
The tooltip and the VoiceOver label say "Remote Access". The tooltip and the
accessibility value name the state: "Off", "On", "Phone connected",
or "Blocked:" followed by the cause. Words name each state,
so no state rests on color alone. The identity line also says whether the
phone serves the card. The slash means off, so the symbol changes only
when the switch is turned on or off, with the Magic Replace transition;
every other change is a change of colour.

## The identity line

`IdentityLine.derive` picks the line from the requester's facts
(`RequesterFacts`). `IdentityStateView` draws it.

| State | Line |
|---|---|
| Remote use off, no reader here | "Turn on remote use from the top right corner." |
| Remote use off, empty reader here | "Insert the card into the reader." |
| Remote use on, no card here, no phone paired or the paired phone offering no card | "Open RefineID remote access on your phone and enter the pairing code:" and the six-box code entry |
| Remote use on after the phone forgot this computer | "*phone* forgot this computer." above the pairing prompt |
| A phone just paired, until its first card status or the 120-second redial window (RAPP v26.11.8 §4.7) | A spinner and "Connecting to *phone*…" in place of the code entry |
| Card in this Mac's reader, name not read yet | "Reading information…" |
| Card in this Mac's reader | *HOLDER NAME* |
| Card in this Mac's reader, no token for it after a while | "Remove the card from the reader for a moment." in orange |
| Card a reader sees only through its antenna (macOS has no contactless reading) | "Push the card fully into the reader's contact slot." in orange |
| Paired phone, its identity offered | "*HOLDER NAME* (via phone)" |
| Paired phone, its card reader empty | "Insert the card into the phone's card reader." |
| Remote use on, macOS denies the local network, no phone paired or none offering an identity | "macOS is blocking RefineID from the local network. Allow it in System Settings › Privacy & Security › Local Network." in red, with an "Open Settings" button |
| Pairing found a phone and could not reach it for another reason | "Could not connect to the phone. Check that the phone and this Mac are on the same network and that RefineID is allowed to use the local network." in red, with an "Open Settings" button |

*HOLDER NAME* is the authentication certificate's common name without
its identifier. When the subject names an organisation, as an
organisation card's does, the organisation follows verbatim after a
comma: "Juutilainen Denis, Testiorganisaatio Oy". The holder name a phone
sends over RAPP is the name alone; the computer reads the organisation
from the certificate.

The local-network denial shows as soon as the switch's browse, one dial
to a phone, or the address check beside a dial is refused, not after a
search times out. A dial to a phone's published service does not report
the denial itself, so the dialer also resolves the service and checks its
addresses. "Open Settings" opens
System Settings at Privacy & Security; when the app is active again it
asks afresh and redials, so the line clears itself with no retry control.

A card inserted into this Mac's reader shows "Reading information…" in the
secondary text color until its token is published and the holder's name
is read, which takes a second or two. A dual-interface reader can see a
card inserted in the contact slot through its antenna; because this build
has no contactless reading, that card asks for the contact slot instead.

### Two or more cards

Each card in this Mac's readers whose identity is published has its own
identity line, its holder's line, ordered by that line in Finnish
collation (å, ä and ö after z, as in Swedish); equal lines keep the order
of their reader slots. The order follows the names alone, so it does not
move as cards come and go. The lines show once every card's name is read;
until then the window keeps "Reading information…".

With one card the line is as above and needs no choice. With two or more,
the lines are radio buttons (`CardChoiceList`) and none is chosen: the
holder clicks the card to use. VoiceOver reads each as a radio button
named by its holder's line, with its selection. Until a card is chosen,
the PIN 2 field and the access number field take no input, Sign is
disabled, and the PIN codes button is disabled. While a document
is being signed or the card read for the stamp, the choice stays as it is.

The chosen card is where every card operation of the window goes
(`CardSelection`, `ReaderTarget`): document signing, the stamp's card
read, the attempts read behind the PIN codes key, and the PIN codes
window's changes and resets. No other reader's card is tried. A card
awaiting activation is the one the activation form acts on, whatever is
chosen; two cards awaiting activation leave the form nothing to act on.
Choosing another card drops the PIN 2 typed and the stamp read for the
card before, and closes the PIN codes window.

When the chosen card leaves, the choice goes with it, and nothing falls
back to the other card. When one card remains, it is the card used, as
with one card; a second card coming back asks for a choice again. A
different card put into the chosen card's reader is not chosen.

Safari lists every published identity, whatever is chosen here.

A paired phone's line takes the first of these that holds:

1. The phone reports no card in the card reader attached to it (RAPP
   v26.11.8 §8.4 item 6): "Insert the card into the phone's card
   reader.", even while its identity is still offered in its grace.
2. The phone's identity is offered: the holder's line. A phone without a
   card reader reporting no card leaves it standing.
3. Otherwise the row shows no remote card, exactly as if no phone were
   paired: the pairing prompt, where pairing another phone replaces the
   pairing. It never names the phone's state or why its card is absent;
   dialling and redialling are not shown (RAPP v26.11.8 §4.7).

An empty reader on this Mac leaves a paired phone's line as it is. Until
the holder's name is read, the holder's line is empty. Only the holder's name is in the primary text color; the rest
of a paired phone's line is secondary.

A paired phone's line names no phone. In "*phone* forgot this
computer" and in the paired list, the phone is named by the
`display_name` its pairing hello sent.

A paired phone's line carries no control: the remote-use switch is the
only control that forgets the phone.

A Mac pairs one phone. The pairing prompt shows only while remote use is
on and no phone is paired. The phone rows of the table above need remote
use on.

## The PIN codes window

`PinCodesWindow` holds `CardManagementView` for the card in this Mac's
reader, the chosen one when there are several: the attempts left, and changing or resetting PIN 1 and PIN 2. The
PIN codes key opens it, while it shows the two keys, and it opens by
itself, once per insertion, when the card's reading says a code is below
the retry floor; a card already in the reader at launch counts as inserted
then. It has no Window menu item, opens at launch only for such a card,
and is not restored. It closes when the card leaves the reader, when
another card or none is chosen, and when the card turns out to await
activation.

While a code is below the floor, the two keys are red and
the window's top section says why the card cannot be used and the way
back: "RefineID does not use PIN 1 with fewer than 3 attempts left." and
"Reset PIN 1 with the PUK, or use other software." (the same for PIN
2). A PUK at two or one tries left keeps the "use other software" text,
since the PUK cannot be reset here. A PUK the card reports blocked keeps
every reset form open: the PUK is presented and the card answers for
itself, so the holder is never kept from a recovery the card would allow.
At four or three tries left nothing is coloured and nothing opens: the
footer row shows the count.

The "Attempts left:" row along the foot of the window lists only the
counters below full. While PIN 1, PIN 2 and the PUK are all full, the
row is not shown.

## The PIN sheet after a refusal

The system's PIN sheet is the only place a Safari login talks to the
holder, so every refusal by the token extension is reported to the system
as a failed authentication, and the sheet comes back: a wrong PIN, a PIN
the card refused before, the retry floor at two tries left, and a blocked
PIN alike. The returning sheet is the holder's sign that nothing was
accepted. A refusal is never reported as a cancellation, which would end
the login quietly as if the holder had pressed Cancel.

A refused PIN forgets the PINs the token holds and nothing else: the token
stays live, so the returning sheet reaches a card that can still answer.
CryptoTokenKit mints a reader card once per insertion, so a token ended on
a refusal would leave the card in the reader with nothing to sign until it
was pulled out and put back. Only a PACE failure, which proves the stored
card access number cannot open the card, ends the token.

## A local card suspends remote use

A card in this Mac's own reader suspends remote use while it is there, so
the Mac neither holds nor dials its session with the paired phone
(hierarchy specification §5.2):

- `CardPresence` reports the card to `PersistentTokenRegistry`. The
  registry withdraws (RAPP v26.11.8 §4.5 item 8): it closes the session
  with `service_withdrawn`, withdraws the phone's published identity, and
  stops browsing for the phone.
- `RequesterTransportPolicy` leaves nothing to dial, so no dial, redial or
  Bluetooth scan starts.
- A pairing search under way ends, and the typed code is dropped.
- An operation the token extension hands over is refused.
- Document signing uses the local card.
- The identity line shows only the local card.

The switch and the pairing stay as they are; the switch's Bluetooth and
local-network watches stop while the card is there. A launch with a card
in the reader starts this way. When the card leaves, remote use resumes
as it was: with a pairing, the Mac finds and dials the phone again
without a code; with none, the pairing prompt returns.

## Running without the window

Closing the window leaves the app running in the Dock. The app holds the
one Bluetooth link to the phone, which the remote card's token extension
uses. Clicking the Dock icon or opening the app again brings the window
back. Only quitting ends the app.

A local card needs no launch: the CryptoTokenKit extension serves it
without the app ever opening, and logging in with it registers no login
item. Background and startup presence follow only from turning remote
use on, which registers the app as a login item. macOS lists it under
General > Login Items, where the holder can remove it, and a removal
stands. A login launch opens no window.

## Document signing

Documents are dropped on the drop area or picked with its file dialog.
Several can wait together. A PDF is signed in place (PAdES). Anything else,
or a mix, is signed into one ASiC-E container. Several PDFs are each signed
into a chosen folder. PIN 2 for a local card is typed in the window. PIN 2
for a paired phone's card is asked on the phone and never reaches the Mac.

Signing comes first and the save panel after. The holder presses Sign,
the card or the phone signs, and the signed file is built in memory; only
then does the save panel open, as a sheet on the window, with the prompt
Save and the final name in the field. A pile of PDFs asks for its folder
once, after every document is signed.

Cancelling the save or folder panel discards the unwritten signatures immediately.
Files already saved remain on disk. A place that is one of the originals, matched through
symbolic links and in either letter case, shows "The signed document
cannot replace the original." and the panel opens again; so does a write
that fails, with its error. In a pile, a file already in the chosen folder
is never overwritten: that document is reported as not saved and the
rest are written.

A signed file is named by its best signature time
(ETSI EN 319 102-1 clause 5.5): the generation time of
the signature timestamp taken while signing, never a document timestamp
taken later. A signature with no timestamp, such as the virtual card's,
is named by the clock. The name is the original's stem, or "portfolio"
for a container over several files, then " - ", the word "signed" in the
app's language, a space, and that instant in UTC with colons replaced by
hyphens. A container name the holder types keeps the suffix when it is
still there and gets it appended when typing replaced it.

In the macOS MVP (`FEATURE_DOCUMENT_VERIFICATION` off), the drop area
reads "Drop documents here to sign them." and is hidden while no card can
sign and no documents are queued. When `FEATURE_DOCUMENT_VERIFICATION` is
enabled, the drop area reads "Drop documents here to sign or verify them."
while a card or phone can sign, and "Drop documents here to verify them."
while none can; then the format row, PIN 2 and "Sign…" are not shown
either.

## Document verification (post-MVP design)

In the macOS MVP, signed document verification is gated off behind
`FEATURE_DOCUMENT_VERIFICATION`. The architecture below specifies the Mac
verification UI when `FEATURE_DOCUMENT_VERIFICATION` is enabled.

"Verify…" sits in the button bar at the bottom of the window, with or
without a card, once a document is listed. It is enabled while documents are waiting and no
signature is in flight, and it verifies every waiting document. The
result opens as a resizable sheet, at a size that shows one whole
signature without scrolling, and scrolls for several documents: one
"Document" section per document, then the
signature sections the Verify screen on iPhone and iPad shows
([ios.md](ios.md#verify)), with the archival level's "Verifiable until"
date, and the trusted-lists section only when
fetching them failed and verification lacks current lists; "Done" closes
it. A document without signatures, an office file or plain text among
them, says "The document carries no signatures." Verifying leaves the
pile as it was, so the same documents are signed next without being
dropped again.

## Settings

The Settings window exists only while at least one pane is compiled in.
The macOS MVP compiles out all three, so the app has no Settings window
and no Settings item in its application menu, and its signatures ask the
shipped qualified Sectigo authority with no visible stamp.

The panes, kept behind their flags: the Time Stamp pane
(`FEATURE_TIMESTAMP_CONFIG`) holds the one RFC 3161 authority signatures
ask, prefilled with the shipped qualified Sectigo service; "Restore
Defaults" puts that service back, and an address the app could not ask is
marked and never asked. With the pane compiled out, the store ignores any
stored address and every signature asks the shipped service. The Stamp pane
(`FEATURE_PDF_STAMP`) holds the toggle to place a visible electronic
signature stamp at the bottom of signed PDF documents. The Signing
Service pane (`FEATURE_SCS`, set by no configuration) holds the
Signature Creation Service switch.

## Web signing (SCS)

The Signature Creation Service is a loopback HTTPS server (`127.0.0.1:53952`)
that web pages sign through. Its app-side listener, keychain identity store,
card backend, native PIN prompt, service coordinator and Settings pane are
compile-gated behind `FEATURE_SCS`, which no build configuration sets until
shipment; its pure protocol, PKI, origin, consent, rate-limit and opt-in
state models live in `CardCore` so their unit suites run on every build.

The Signing Service pane is the setting the holder turns on. Turning it on
mints the localhost TLS chain on first use, requests constrained user trust
for the root authority, and binds TCP port `53952` without endpoint reuse.
Only one DVV SCS implementation can own `127.0.0.1:53952` at a time: if
another local process or vendor SCS already holds port `53952`, the listener
fails immediately, logs an always-on error to the unified log (`fi.refineid.ReFineID`,
category `scs`), and surfaces the port conflict in the Signing Service pane
rather than failing silently. Turning the setting off stops the listener,
cancels any in-flight connection or PIN prompt, clears pending transactions
and card-leaf caches, and removes the server private key, leaf certificate,
root certificate, chain record and user-domain SSL trust settings from
Keychain (leaving only `fi.refineid.scs.enabled = false` in `UserDefaults`).

It implements the DVV specification
[`dvv_scs_v1_3`](../references.md#dvv_scs_v1_3). Chapter 2 is normative;
chapter 3 is advice.

| Section | Requirement | The server |
| --- | --- | --- |
| §2.1 | HTTPS `Origin` only (`http://` `SHALL NOT` be processed); bodies up to 100 MiB; holder shown the request's `Origin`. | Refuses any non-`https://` or malformed `Origin` with `403` before touching the card or UI, bounds request bodies to 100 MiB without buffering past the ceiling, allowlists `Host` to `127.0.0.1`/`localhost` (optional `:53952`), scopes CORS preflights to `/version` and `/sign` (`Max-Age: 600`), and requires preflighted `Content-Type` essence (`application/json` or `application/jwt`) on `POST /sign`. |
| §2.3 | Offline root CA (private key deleted after issuance) plus short-lived server leaf (`CN=127.0.0.1`, SAN `localhost` and `127.0.0.1`), chain served over TLS. | Generates an ephemeral P-256 root key in memory (`cA=TRUE, pathLen=0`, critical `NameConstraints` permitted only to `DNS:localhost`, `127.0.0.1/32` and `::1/128`), signs a 397-day non-CA server leaf over a non-extractable Keychain P-256 key bound by application tag and public key bytes, discards the root key on return, serves `[leaf, root]` over TLS, rotates within 30 days of expiry, and constrains user trust settings to SSL policy on `127.0.0.1` and `localhost`. |
| §3.5 | Never sign silently. | Every request that reaches signing asks for a fresh PIN in a single-use zeroizing store (`Pin1`/`Pin2`), clearing the `NSSecureTextField` immediately; remembered PIN 1 is never used, and retry-floor refusals end before prompting. Caller responses report generic `"PIN rejected"` without leaking remaining attempt counts (attempt counts appear only in holder UI). |
| §3.7 | Show the signed content where possible; signing unseen content is allowed. | Shows the bidi-sanitized and length-bounded `Origin` (or explicit missing-Origin warning), action, holder name read from the `ChipSerial`-bound card session, and the SHA-256 hex digest of the exact to-be-signed bytes. Plain JSON authentication challenges forbid `;` in the nonce so they cannot forge three-field transaction challenges. |
| §3.10 | Any local application can send requests; a pairing token with a permanent cookie is suggested, not required. | Uses PIN-plus-hardened-consent rather than §3.10 cookies: unmodified DVV SCS 1.3 relying services issue credential-less `fetch` calls without `credentials: "include"`, and browser cross-site cookie partitioning / Safari ITP blocks third-party cookies to `https://127.0.0.1:53952` from relying-party pages. Browser callers are constrained by HTTPS `Origin`, `Host`, preflighted `Content-Type`, per-origin prompt rate limiting with post-refusal cooldown, non-focus-stealing attention requests (`requestUserAttention`), a pending-request indicator, one active sign at a time (`GET /version` remains non-blocking), and prompt cancellation on disconnect, timeout or stop. |

Accepted protocol and local-process residuals:

- A same-UID local process can connect to `127.0.0.1:53952` with a forged `https://` `Origin` header; protection against local forgery rests on the non-focus-stealing prompt, per-origin rate limiting, visible SHA-256 digest of the exact bytes being signed, and physical smart-card PIN entry.
- DVV SCS 1.3 §2.7.2 fixes the transaction JWE key as the raw P-256 ECDH shared secret (`SymmetricKey(data: shared)`) without an HKDF step, and carries a self-asserted `serverCert` inside the `begin` JWS with no public CA profile. Both wire choices are retained for DVV SCS 1.3 interoperability: ECDH key pairs are fresh single-transaction keys with a 60-second pending TTL cleared on stop, and relying-service authenticity for browser callers rests on the browser-enforced `Origin` header, challenge binding (`origin;nonce;serverKey`), ECDH confidentiality, and holder PIN approval.

## Development builds

Every failure path reports to `DevErrorLog`. The Errors window is a
floating panel. It opens by itself when an error arrives, without taking
focus, and the Window menu opens it too. The Diagnostics window exists only
in development builds as well. TestFlight and Release builds have neither.
