# Rule #1 – PIN codes never travel over any network
- PIN codes (PIN1 and PIN2) never leave the phone when accessed via RAPP.
- RAPP must absolutely deny any attempt to transport PIN codes.
- PIN1 is cached on-device; PIN2 prompts appear only on the phone.

# Rule #2 – Zero PIN and PIN-length logging across all environments
- Never log, trace, display, or format PIN bytes, candidate PIN lengths (e.g. `\(pin.count)`), or development PIN role identifiers in log sinks, audit records, test attachments, or error strings.
- Never commit test PINs or card secrets.

# Rule #3 – Comments describe the code, never its history
- Comments explain what the code does now and the constraints it honors.
  Past bugs, previous implementations, and explanations of what a fix changed
  belong in commit messages, not source comments. No measurement dates
  in comments.

# Rule #4 – Everything the software stores in the keychain lives under `fi.refineid`
- Every keychain service the software creates starts with `fi.refineid`. That prefix is the whole deletable namespace: wiping it forgets every card number, pairing, and credential the app holds, and nothing else.
- That namespace holds software-generated state only. Anything owned by a human stays outside it, so no cleanup can reach it.

# Rule #5 – Development builds make every error visible
- Every failure path (refusal, transport close, card or reader error, failed operation) reports to `DevErrorLog` inside `#if DEBUG`, from the app and from both token extensions.
- A development build shows the errors live (the Errors window on the Mac, the error pill and the Diagnostics screen on iPhone and iPad) and writes each one to the unified log, subsystem `fi.refineid.ReFineID`, category `errors`.
- A message names the event and its cause only: never a PIN or its length (Rule #2), a card access number, a name, certificate content, a device name or a serial number.
- TestFlight and Release builds compile none of it and log nothing.

- Please No AI attribution spam in commits.
  No `Co-authored-by` / `Signed-off-by` / `Reviewed-by`
  or any AI-naming trailer; subject + body only. 
- Apple uses PascalCase.
- ASCII only in source, UTF-8 only where required.
- New source files carry `Copyright 2026 Petri Koistinen` with no
  email address and HTTPS license URLs; shell scripts carry the
  one-line form under the shebang.
- No Magic Codes - define everything (see [Types and numbers](#types-and-numbers)).
- After a feature commit, install that build on every machine that
  can run it: `Scripts/apple-app-store-connect-release-manager.swift
  install-devices`. The commit is the cheap backup; the Mac, every
  connected iPhone or iPad, and the iPad simulator must match it. The
  install stamps the version for its build and restores
  `Version.xcconfig` afterwards, so no stamp reaches a commit.
- Apple builds, signing, provisioning and installs go only through
  `Scripts/apple-app-store-connect-release-manager.swift`; no shell
  scripts for them. That covers device and Mac installs (`install-*`),
  version stamps (`stamp`), and store and TestFlight work. Signed builds
  use the App Store Connect API key, so capabilities named in the
  entitlements are provisioned without an Apple ID in Xcode. Never sign,
  archive, or export with raw `xcodebuild`, Xcode
  Organizer, or a handwritten sequence, and never pass `DEVELOPMENT_TEAM`
  on the `xcodebuild` command line: the override breaks automatic signing
  and fails with `No Account for Team` even when the certificates are
  on the Mac.
- Reusable automation lives as plain scripts under `Scripts/`, each with a
  usage header, so any agent of any vendor can discover and run them. Keep
  core project rules vendor-neutral in this AGENTS.md; reusable skills for
  different AI agents (Antigravity, Codex, Claude, etc.) are also welcome when
  committed to the repository (for example under `.agents/skills/<name>/SKILL.md`
  or agent-specific skill paths) so they live in version control rather than
  local agent memory alone.
- Verify from specifications, don't wild guess.
  `Documentation/references.md` indexes which one governs what.
  Cite what a source proves, and say what it does not.
  Where observation contradicts Apple's docs, the recorded
  exchange wins and is cited as observation, not spec.
- The quality gates are mandatory git hooks, not suggestions. Activate
  once per clone: `git config core.hooksPath Scripts/githooks`. Pre-commit
  and pre-push run `Scripts/lint.py`; `commit-msg` enforces subject and body
  only with zero trailers. Never commit or push with `--no-verify`, never
  disable or work around a gate to land a change, and never leave hooks
  uninstalled. Fix findings instead of dodging them.
- Agents build into temporary or worktree-local derived-data paths
  (`Scripts/test.py` uses `build/DerivedData` and unregisters its app
  bundles on exit), and `install-macos` purges every stale Launch Services
  registration of the app's bundle identifiers
  (`purge-stale-registrations` does it alone); after every install macOS
  local-network privacy follows only `/Applications/RefineID.app`.
- A signing format is done only when the EU DSS validator reports the
  release level for what the Swift signer writes: `Scripts/dss-gate.py`,
  step 9 of the pre-push tier (`Documentation/testing-strategy.md`).
- UI tests live in their own test plan, `RefineIDUITests.xctestplan`, and
  run only off the workstation's screen; the default plan and the hook
  gates run none. Each tier's scope is in `Documentation/testing-strategy.md`.
- `RefineIDTests` run in `RefineIDTestHost`, the app's sources under their
  own bundle identifier, so a test run never shares privacy permissions,
  keychain or single-instance identity with the installed app.
- Commit often when compiles and lint is clean. Push when feature is ready.
  Subject and body only: no AI attribution, co-author, sign-off, or review
  trailers.
- Reading does not require a worktree; writing does. The main checkout is
  never edited directly. Before writing code or modifying files for any task,
  create a dedicated git worktree strictly under `../wt/`
  (`../wt/refineid-apple-<topic>`) on a `<topic>` branch. Never
  work directly on `main` or modify files in the main checkout.
- All worktrees MUST live strictly under `../wt/`, never loose beside
  repositories or under `/tmp/`.
- Never put a git worktree under `/tmp`. It is cleared on reboot and takes the
  branch's only checkout with it.
- One task, one worktree, one branch (`<topic>`), one pull request per branch.
  Run `Scripts/agent-housekeeping.py` when starting and keep the house clean.
  Merge the pull request after mandatory local verification and any distinct
  required remote checks pass, then remove the worktree and branch
  and fast-forward `main`. Full workflow:
  `Documentation/process/agent-worktrees.md`.
- Clean worktrees at the start and end of every task: run
  `Scripts/agent-housekeeping.py --clean` before creating your worktree
  and again before finishing. It removes only worktrees whose branch is
  merged into main, whose tree is clean, that hold no unpushed commits,
  and that have been idle for over a day; everything else is left alone.
  If your own branch just merged and is too fresh for `--clean` to take,
  remove it yourself once its tree is clean and pushed, then delete the
  branch and fast-forward local main. If your pull request is still open
  when you finish, leave the worktree in place — a later start-clean reaps
  it after merge. Verify with `git worktree list`.
- Never poll background commands or set rapid check timers (e.g. 10s-30s).
  When running builds, tests, or async tasks, execute asynchronously and
  wait strictly for system completion notifications.
- Less is more. Terse is better.
- Do not leak personal or private information in commits.
- Never store device UUIDs or UDIDs in version control; discover
  connected hardware and booted simulators dynamically at runtime.
- When stuck, research with fellow AI available.
- If something is not working, it is by default a bug in OUR code (or
  test harness), not a feature of the platform. "Impossible/blocked"
  claims require exchange-level evidence from a clean-slate repro.
- All tests must have intent, integrity, and impact — trust is the product
  tests bring (`Documentation/testing-strategy.md`).
- Always test and verify features with automated tests and end-to-end
  verification before handing over to the user. Never claim features work
  without automated verification.

## Agent roles and authority

The front agent owns task decomposition, integration, publication, and
installation under the owner's standing authorization, including the
authorizations stated in this document, and may complete small
or tightly coupled changes itself rather than delegating. An
implementation agent owns only its assigned worktree and brief.
General instructions in this document to commit, push, open pull
requests, merge, review, file issues, or install apply to the
front agent. An explicit owner order may delegate commit on and push
to the assigned task branch for one run, with the commit and scan
rules in the brief; opening pull requests, review, issue filing,
installation, and merge are never delegated to an implementation
agent. Workers report observed problems in their handoff for the front
agent to confirm and file immediately. Where independence is required,
the front agent runs the review using a model from a different family
than the one that wrote the change.

## Rules live here, not in an agent's memory

Every rule, decision, finding, and reusable agent skill an agent should
remember lives in this repository, never only in an agent's memory: a design
rule in `Documentation/design/`, a defect in an issue, a working rule in this
file, and reusable agent skills (Antigravity, Codex, Claude, etc.) under
`.agents/skills/`. This file states each rule in a line and points to the
reading behind it; the readings live in `Documentation/`, not here. Design
documents are English only; UI text is quoted by its English source
string, or in the original language where the term itself is the
subject.

## Commits and integration

- Commits are cheap backups. The front agent makes small, focused commits
  often, without asking for permission, once the required commit checks
  pass. Workers commit and push only under an explicit owner order in
  the brief.
- Complete the integration without waiting for another instruction
  (this instruction applies to the front agent; workers follow their
  brief): push
  the task branch, open a pull request, and merge it into `main` once the
  required checks pass. Apple build and test checks run locally; the GitHub
  Swift workflow is manual-only and is not a merge requirement. Sync local
  `main` with the merged remote.
  Use squash merges to keep the `main` history linear; do not use merge commits.

## File bugs when problems are seen

- An issue nobody can start on now carries the `deferred` or `blocked`
  label, and a comment naming what ends that state. An unlabeled issue
  is actionable. The two states and their exits are defined in
  `Documentation/process/issue-states.md`.
- Standing instruction: as soon as the front agent observes a confirmed
  defect or quality gap in existing code, tests, scripts, documentation,
  or hardware behavior -- or confirms one reported in a worker handoff --
  it files a GitHub issue (`gh issue create`, with `-R <owner>/<repo>`
  when filing from another checkout) immediately in the owning repository
  with sanitized evidence, without waiting for user permission or the end
  of the task, whether the fix will happen next or in a later branch
  (following the secrecy, personal-data, and security-reporting rules below). Apply the
  `deferred` or `blocked` label with an exit comment per above whenever
  the issue cannot be started now. Do not file issues for defects in the
  current branch's own unmerged changes; fix those in the branch. An
  implementation agent reports observed problems in its handoff instead
  of filing them directly.
- The front agent searches existing open issues first, reuses any
  matching issue by adding only new, useful evidence instead of
  creating a duplicate, and groups findings only when they share a
  cause and can be resolved by one focused change.
- State the observed behavior, expected behavior, affected repository-relative
  paths, reproduction or inspection evidence, impact, and acceptance checks.
  Distinguish observations from hypotheses and specification requirements.
  Never claim an unexecuted test or hardware operation was verified.
- Keep speculative improvements in working notes until they have a concrete
  problem and useful acceptance criteria. Avoid issue spam and severity claims
  unsupported by evidence.
- Never put credentials, PIN data or candidate lengths, card secrets,
  personal data, private workspace paths, or persistent device identifiers
  in issue text, logs, screenshots, attachments, or reproduction fixtures.
  Report security-sensitive findings through the repository's private
  reporting process; if no safe channel is available, notify the user
  without publishing sensitive details.
- An issue does not excuse a broken gate or incomplete work needed to make
  the current task correct. Fix findings required for the task before handing
  it over; file independently deferred work with a clear scope.
- Link newly filed or reused issues in the task handoff. If issue creation is
  unavailable, preserve a sanitized finding locally and report that it was
  not filed; never silently discard it.

## Comments and decisions describe the present

- Rule #3 covers code: comments explain what the code does now and the
  constraints it honors. Past bugs, previous implementations, decision
  dates, and explanations of what a change changed belong in commit
  messages, not source comments. A feature flag's comment names the
  current behavior on each platform and how to flip it, never the
  meeting that flipped it last.
- `Documentation/decisions.md` records lasting architectural and
  security rationale only: crypto and protocol choices, PIN custody,
  trust anchors, privacy postures. Feature scope and release contents
  live in `Documentation/release-plan.md` as current state, and their
  history lives in git log. Do not add a dated entry for scoping a
  feature in or out.
- An entry a later change supersedes gets a one-line superseded note
  at its top, so the log never claims false current state.

## Two implementations on purpose

`CardCore` and `RappEngine` implement the card stack and the RAPP
protocol in Swift although refineid-core implements them in Rust. That
is the maintainer's design, not duplication to be removed: two
implementations in two languages against one document and one set of
conformance vectors show which parts of a protocol are specification
and which are habit. Read
[two-implementations.md](https://github.com/refineid/refineid-core/blob/main/doc/architecture/two-implementations.md)
before proposing to move this repository onto the Rust crates. The
obligations it brings: a wire change is finished only when both engines
pass the regenerated vectors (`Documentation/rapp-conformance/` is a
byte-identical copy of core's `doc/protocols/vectors/`), and the wire
version triple moves with every change of wire vocabulary. The RAPP
document version and the wire version are one stamp (`[Year, Month,
Day]`): a change of either moves both, the documents in
`Documentation/protocol/` and the corpora are core's, byte for byte,
under the new stamp's names, and every citation follows, in both
repositories at once. The spec is a working document: update it as the
details are worked out.

## Types and numbers

Two rules from refineid-core bind this repository too: refinement types
and no magic numbers. Define everything.

Refinement types:

- Read
  [refinement-types.md](https://github.com/refineid/refineid-core/blob/main/doc/architecture/refinement-types.md)
  and its case study before designing or reviewing a type.
- A type is a predicate: input from the wire, the card, the platform or
  storage crosses one border, with one constructor that checks every
  specification predicate once, and downstream code trusts the result.
- Every byte is meaning, transit or citation. Nothing raw sits beside a
  typed value, and no byte-like parameter stands where a nominal type
  belongs.
- The policy's review questions are the checklist for writing and review.

No magic numbers:

- No anonymous numeric literal in production code or ordinary tests. Every
  protocol code, status word, tag, size, offset, limit, timeout and count
  is a named constant or derives from one. Writing a hexadecimal value in
  decimal does not name its meaning.
- No hand-typed hexadecimal arrays, not even in tests. A wire buffer or an
  expected fixture is assembled from the same named constants the
  serializer uses; a synthetic test payload is an ASCII string.
- A raw wire value lives only in the initializer of a truthful named
  constant, or in one named constant holding an opaque, externally
  specified block, such as a known-answer vector, a registered identifier
  or an object identifier, with a citation to its source.

## STPA in design

Every design includes a short System-Theoretic Process Analysis (STPA),
sized to the change. [stpa-rapp.md](https://github.com/refineid/refineid-core/blob/main/doc/security/stpa-rapp.md) is the worked example and the
record for RAPP and its applications.

- Ground the analysis in the losses (L-n) and hazards (H-n) the record
  already names. Add a loss only when a real stakeholder could suffer it
  and no recorded loss covers it, and a hazard only for a real system
  state that leads to a loss.
- Do not invent imaginary losses, hazards or threats to fill the method.
  A few real ones beat a long list.
- Describe the control structure the change touches: the controllers,
  their control actions, and the feedback each gets. Look first for
  missing, late or misleading feedback; a controller acting on a stale
  process model is the usual cause of an unsafe control action.
- List the unsafe control actions (UCA-n) the affected controllers could
  issue or fail to issue, the hazards each leads to, and the controller
  constraints (CC-n) the design enforces against them.
- A small change records its analysis in the pull request, and a change
  with no control action or feedback to analyse says so in one line. A
  change to the control structure updates the STPA record that covers it.

## No backwards compatibility

- When code, a script, a command, an API, a file format or a setting is
  replaced, remove the old one in the same change. Do not leave
  compatibility wrappers, deprecated aliases, forwarding shims, fallback
  readers or migration paths behind.
- Update every caller, hook, CI job and document to the replacement in that
  same change instead of keeping the old entry point alive for them.

## Certificates and trust

- The only certificates shipped are the EU Official Journal's
  list-signing certificates, which bootstrap the EU trusted lists
  (ETSI TS 119 612). Every other anchor comes from the card when one is
  present (its EF.4334 root and EF.4336 issuing CA) or from the trusted
  lists at runtime. No other certificate, fingerprint, pin or trust
  policy is added without the owner's decision.
- Owner's decision of 2026-11-07: the DVV Gov. Root CA G3 roots and the
  Sectigo Qualified Time Stamping Root R45 leave the software. The
  Finnish trusted list names DVV's services by their issuing CAs ("DVV
  Citizen Certificates - G4E" and "G4R", "VRK Gov. CA for Citizen
  Certificates - G3", the organisational and service CAs), and the
  Spanish list names Sectigo's qualified time-stamping service by
  "Sectigo Qualified Time Stamping CA R35", so neither root is an anchor
  a trusted list grants. Accepted consequence: a fresh install verifies
  a card-less signature only after it has fetched the lists once.
- This is what the code does. `EuListOfTheListsSigners` ships the six
  certificates and `DocumentVerification.verify` anchors only on
  `TrustAnchors(trustedLists:)`, read by `TrustedLists` and fetched by
  the app's `TrustedListStore`. Decision record in
  `Documentation/decisions.md`, 2026-11-07.
- Describe what the code does and cite the source; ask the owner before
  changing trust behavior.

## Validation follows the change

- Mandatory hooks select the validation lane; agents never bypass them.
  Only explicitly allowlisted prose-only changes qualify for documentation
  checks: whitespace and applicable repository-local links. Keep shared
  working-method copies identical across the five active implementation repos.
- Code, tests, dependencies, build configuration, gate scripts, mixed changes
  and unknown paths retain the existing strict engineering gates. Agent skill
  or confidence never waives those checks. Executable documentation and build
  inputs do not qualify as prose merely because they use Markdown.
- Commit classification covers the staged change. Push classification covers
  every outgoing commit and ref, including changes later reverted. Uncertain
  classification takes the full lane; a failed documentation check fails the
  hook. Changing the classifier or its hooks requires the full lane itself.
- Review and validation are separate: consequential policy changes need
  independent review, but prose alone needs no application build, signing,
  installation or hardware test. Install and hardware instructions apply only
  when the change affects the relevant application or card behavior.

## Independent review

- Review is tiered per the working method. Before a pull request
  merges, review its diff independently with a premier frontier model
  from a family distinct from every family that authored any part of
  the diff, unless the change is eligible for self-review.
- Deep reviews -- protocol, cryptography, concurrency, state-machine,
  security-critical, signing, or shared cross-platform contract
  changes (and any change whose tier is unclear) -- require at least
  two premier reviewers: prefer distinct non-author families first,
  with at least one reviewer from a family distinct from every
  authoring family. Run all available eligible premier families in
  parallel; if only one distinct premier family is available (for
  example due to quota or outage), a distinct fresh-context premier
  variant of the authoring family (such as `gemini-4-carbon-high` or
  `gemini-4-argon-high` reviewing `gemini-4-neon` work, or vice versa,
  from an isolated empty directory with zero shared context) may fill
  the second premier slot before falling back to secondary harnesses
  below.
- Premier reviewers (as of 2026-11; pick families distinct from every
  authoring family at the strongest available reasoning tier):
  - **Anthropic**: `agy` with `claude-opus-5-5-high`
    (Claude Opus 5.5 / High).
  - **Google**: `agy` with `gemini-4-carbon-high` (or
    `gemini-4-neon-xhigh` / `gemini-4-neon-high` / `gemini-4-argon-high`
    as distinct variants).
  - **OpenAI**: `codex exec` with `--model gpt-6.2-astra
    -c model_reasoning_effort=xhigh` (GPT-6.2-Astra / xhigh;
    maintainer-authorized for this project when installed and within
    quota).
- Frontier rankings and CLI catalogs evolve over time; agents may
  check <https://artificialanalysis.ai> alongside each CLI's model
  list (for example `agy models` or Codex's available models) to pick
  the strongest currently available frontier model per family instead
  of using weaker reviewers while premier models are available.
- Filter candidates first by family independence, authorization, and
  availability, and fill required slots from eligible premier families
  first (with a distinct fresh-context premier variant allowed for the
  second deep-review slot as noted above). Use fallback harnesses --
  `claude`, `opencode`, or `muse` -- only per unfilled required slot
  when no eligible premier family remains available due to missing CLI,
  authorization, quota, outage, or same-family exclusion, selecting
  the strongest listed non-usage-billed / included-quota model whose
  training organization differs from every authoring family and from
  every reviewer family already counted for the diff. Never invoke
  usage-based billed models such as `muse-wonder-1.0`. If the required
  minimum of independent reviewers (one for standard review, two for
  deep review) cannot be met, stop and report to the owner instead of
  merging unreviewed.
- A model family is the organization that trained the model (human-only
  authorship excludes no family). When a reviewer's family is
  uncertain, treat it as same-family and skip it; if an AI author's
  family is uncertain, ask the owner.
- Run every reviewer headless from an empty scratch directory,
  supplying the diff in the prompt (reading any prompt file into a
  variable or stream and checking that the read succeeded before
  launching) and explicitly instructing it not to use any tools. Use
  each CLI's strictest read-only sandbox and plan/no-edit mode -- for
  example, on POSIX shells `command agy --sandbox --mode plan
  --disable-slash-commands --model <model> -p "$prompt"` and
  `command codex exec --ignore-user-config --model gpt-6.2-astra
  -c model_reasoning_effort=xhigh --ephemeral --skip-git-repo-check
  --sandbox read-only --json -o OUT_FILE - < PROMPT_FILE`; on Windows
  PowerShell resolve executables directly via `& (Get-Command agy
  -CommandType Application)` with `-p (Get-Content -Raw -ErrorAction
  Stop PROMPT_FILE)` or pipe `Get-Content -Raw -ErrorAction Stop
  PROMPT_FILE | & (Get-Command codex -CommandType Application) exec
  ... -`. Always bypass shell aliases or functions that add
  `--dangerously-skip-permissions`,
  `--dangerously-bypass-approvals-and-sandbox`, `--full-auto`, or
  `--yolo`, never grant write or auto-approval permissions, and frame
  the request as a code review from the project's author.
- Check every finding against the code. Fix the real ones and list the
  rejected ones, with the reason, in the pull request description.

## Working method

Read [Documentation/process/working-method.md](Documentation/process/working-method.md) before starting: the roles (front agent, implementation agents), what a brief contains, the feedback loops, and which documentation is kept. The same file is in every RefineID repository.
