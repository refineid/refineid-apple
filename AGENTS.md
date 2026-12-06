# refineid-apple

macOS, iOS, and iPadOS apps, CryptoTokenKit extensions, and Swift
reference implementation of the card stack and RAPP.

## Hard stops (zero exceptions)

- **Worktrees only:** never edit the main checkout or put worktrees
  under `/tmp`; use `../wt/refineid-apple-<topic>` ([agent-worktrees.md](Documentation/process/agent-worktrees.md)).
- **No credential transport:** PIN1, PIN2, PUK, and CAN never travel over
  any network (including RAPP; PIN1 cached on-device, PIN2 prompts only
  on the phone; [credential-custody.md](https://github.com/refineid/refineid-core/blob/main/doc/security/credential-custody.md)).
- **Zero credential logging:** never log or format PIN1, PIN2, PUK, CAN,
  candidate lengths (`\(pin.count)`), or offsets anywhere. Debug builds
  report failures to `DevErrorLog` (`#if DEBUG`, unified log
  `fi.refineid.ReFineID` / `errors`) with event/cause only; TestFlight
  and Release builds log nothing.
- **Keychain namespace:** everything stored in Keychain lives under
  `fi.refineid.*` (app-managed state only — pairings, credentials, and
  remembered CAN — so wiping it forgets all app state and nothing
  external owned by the user).
- **Public repo:** never put credentials, personal data, device
  UUIDs/UDIDs (discover hardware/simulators dynamically), private paths,
  or private repo names in commits, PRs, issues, logs, screenshots, or
  fixtures.
- **No gate bypass:** enable hooks once (`git config core.hooksPath Scripts/githooks`;
  runs `Scripts/lint.py`, `Scripts/dss-gate.py`, and trailer checks);
  never `--no-verify` or weaken checks.

## Engineering and build

- **Builds, signing & installs:** go **only** through
  `Scripts/apple-app-store-connect-release-manager.swift` (never raw
  `xcodebuild`, Xcode Organizer, or passing `DEVELOPMENT_TEAM`).
  After feature commits, install via `install-devices` (Mac, connected
  iOS/iPadOS devices, iPad simulator); `install-macos` purges stale
  Launch Services registrations so macOS local-network privacy follows
  `/Applications/RefineID.app`.
- **Tests:** `Scripts/test.py` uses worktree-local `build/DerivedData`
  and `RefineIDTestHost` (isolated bundle ID). UI tests live in
  `RefineIDUITests.xctestplan` only ([testing-strategy.md](Documentation/testing-strategy.md)).
- **Two implementations, types, STPA & no backwards compat:** Swift
  `CardCore`/`RappEngine` is a deliberate second reference implementation
  sharing conformance vectors with `refineid-core`. Follow `refineid-core`
  [refinement-types.md](https://github.com/refineid/refineid-core/blob/main/doc/architecture/refinement-types.md)
  (no magic numbers), size STPA to the change, and delete replaced
  code/APIs in the same change.
- **Style & docs:** PascalCase, ASCII-only source, `Copyright YEAR Petri Koistinen`
  on new files. Comments describe present behavior only; `Documentation/decisions.md`
  holds lasting architectural/security rationale only. Cite primary specs
  ([references.md](Documentation/references.md)).

## Workflow and review

- **Roles, issues & review:** follow [working-method.md](Documentation/process/working-method.md)
  (keep byte-identical across the 5 active repos). Only the front agent
  writes to the issue tracker (judgment call, not a reflex; search open
  issues first; discuss ambiguous findings with the owner or file clear
  out-of-scope defects directly; unactionable issues carry `deferred` or
  `blocked` with an exit trigger per [issue-states.md](Documentation/process/issue-states.md)).
  Independent review uses a distinct training organization via
  [.agents/skills/deep-code-review/SKILL.md](.agents/skills/deep-code-review/SKILL.md).
- **Commits & integration:** imperative commits, no attribution trailers.
  Front agent runs `Scripts/agent-housekeeping.py --clean` before/after
  write tasks, opens PRs, and squash-merges once local hooks, required
  review, and any hardware acceptance pass (GitHub Swift workflow is
  manual-only, not a merge gate).
