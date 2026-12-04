# Plan: OpenCode Support

## Working Protocol
- Use parallel subagents for independent tasks (reading, searching, implementing across files)
- Mark steps done as you complete them — a fresh agent should be able to find where to resume
- Run tests after each step before moving on (via subagent; 120s build / 30s test timeouts, `make kill-build` on a hang)
- If blocked, document the blocker here before stopping

## Overview
Show OpenCode sessions (desktop app and TUI) as panel rows and in History search. OpenCode v2 has no hooks we can use cheaply, but both of its front ends write every session to one SQLite database, so seshctl polls that database the same way it polls Open WebUI. The DB-mirroring code Open WebUI uses gets generalized so both polled tools share it.

## User Experience
1. The user chats in OpenCode, either in the desktop app or in `opencode` in a terminal. Within ~2s a row appears in the panel: the headline is the session title (e.g. "Greeting"), the folder is the session's directory, the model pill shows the model (e.g. `gpt-oss:20b`), and the message preview shows the last ask or reply.
2. While OpenCode is generating, the dot is green (working). When the turn ends, it turns gray (idle). An hour after the last activity the row counts as completed.
3. Enter (or a click) on the row:
   - If `OpenCode.app` is installed, seshctl opens `opencode://session/<id>` and the desktop app switches to that session. Live, closed, and History rows all do this.
   - If the app isn't installed, seshctl runs `opencode -s <id>` in a new tab of the frontmost terminal, in the session's folder. If that fails, the command is copied to the clipboard (the existing resume fallback).
4. `x` on an OpenCode row ends it (stale), and it stays ended until the session has newer activity, the same as Open WebUI.
5. Typing in the panel finds OpenCode messages and titles in the **History** section.
6. Subagent sessions (those with `parent_id`) and archived sessions never appear as rows.
7. Fork (`f`) isn't supported; it dismisses like other tools without a fork command.

## Architecture

### Current
Open WebUI is the only polled tool. Every refresh, the view model asks `OpenWebUIChatReader` for recent chats. The reader opens the DB only when the file or its WAL mtime changed. `SeshctlDatabase.syncOpenWebUIChats` then upserts one `sessions` row per chat. History indexes the same DB through `OpenWebUIAdapter`.

```mermaid
flowchart LR
  subgraph refresh["SessionListViewModel.refresh() every ~2s (main actor)"]
    R[OpenWebUIChatReader.chats] -->|mtime changed?| DB1[(webui.db read-only)]
    R --> S[syncOpenWebUIChats]
    S --> SDB[(seshctl sessions)]
    SDB --> L[listSessions → rows]
  end
  subgraph search["Keystroke → History"]
    A[OpenWebUIAdapter] -->|cursor: updated_at| DB1
    A --> FTS[(recall_entries / recall_titles)]
  end
```

### Proposed
Add an OpenCode reader and adapter next to Open WebUI's. Both readers produce a tool-neutral `PolledSession` value, and one `syncPolledSessions(_:tool:hostApp:)` writes the rows. Open WebUI's existing behavior and tests stay the same.

```mermaid
flowchart LR
  subgraph refresh["SessionListViewModel.refresh()"]
    OW[OpenWebUIChatReader] -->|map| PS[PolledSession list]
    OC[OpenCodeSessionReader] -->|mtime of opencode.db + -wal| OCDB[(~/.local/share/opencode/opencode.db read-only)]
    OC -->|map| PS2[PolledSession list]
    PS --> SY[syncPolledSessions tool:.openWebUI]
    PS2 --> SY2[syncPolledSessions tool:.openCode]
    SY & SY2 --> SDB[(seshctl sessions)]
  end
  subgraph enter["Enter on OpenCode row"]
    E[SessionAction.execute] --> Q{OpenCode.app installed?}
    Q -->|yes| DL[open opencode://session/ses_…]
    Q -->|no| T[TerminalController.resume: opencode -s id in frontmost terminal]
  end
  subgraph search["History"]
    AD[OpenCodeAdapter] -->|cursor: time_updated ms| OCDB
    AD --> FTS[(recall store)]
  end
```

**Runtime flow.**
1. `refresh()` calls `syncPolledTools()`, which runs each injected reader. `OpenCodeSessionReader.sessions()` stats `opencode.db` and `opencode.db-wal`, and returns the cached result if neither changed. OpenCode writes the WAL on every streamed token, so expect a read about every 2s while it's generating, and none while it's quiet.
2. On a change it opens a read-only `DatabaseQueue` and runs one query: top-level (`parent_id IS NULL`), non-archived sessions in `session_v2` with `time_updated` in the last 14 days, newest 20. For each one it takes the latest `user` message text (`session_message.data → $.text`) and the latest assistant text part (`session_part` with `type = 'text'` of the newest `assistant` message, `$.text`). Correlated subqueries use the existing `(session_id, type, seq)` index, so cost stays roughly constant.
3. Status, from `session_v2` (all times are epoch **ms**): `time_busy > COALESCE(time_idle, 0)` and busy for less than 10 min → working; otherwise idle if `time_updated` is less than 1h ago; otherwise completed. Same thresholds as Open WebUI, shared through `PolledSession`.
4. Model: the `session_v2.model` JSON `$.id` (e.g. `gpt-oss:20b`). It passes through `TranscriptModelScanner.displayName` unchanged.
5. `syncPolledSessions` upserts by `(tool, conversation_id = ses_…)`, writes only changed rows, and deletes rows whose session left the window. `pid` stays nil, so the reaper ignores the rows. A failed read returns nil and nothing is touched.
6. Title and model maps: the view model keeps `polledById: [SessionTool: [String: PolledSession]]` and looks up the title and model there for both tools, replacing `openWebUIChatsById`.
7. History: `OpenCodeAdapter` reads user messages (`session_message.type='user'`, `$.text`) and assistant text parts whose message has `$.time.completed` set, from rows with `time_updated >= cursor`. Titles come from `session_v2.title`. The cursor is JSON `{messageUpdatedAt, sessionUpdatedAt}` in ms. Dedup on `(text_hash, agent, session_id)` absorbs the `>=` overlap.

Nothing new is persisted beyond the existing `sessions` rows and recall store. Reader caches live in memory on the main actor.

## Current State
- Polled-tool template: `Sources/SeshctlCore/OpenWebUI.swift` (registry + `OpenWebUIChat` + `OpenWebUIChatReader`), `Sources/SeshctlCore/Database+OpenWebUI.swift` (`syncOpenWebUIChats`), `Sources/SeshctlRecall/Adapters/OpenWebUIAdapter.swift`.
- Wiring: `SessionListViewModel` (`openWebUIReader` init param, `syncOpenWebUI()`, title/model switches around L360–565), `SessionAction.execute` special cases `.openWebUI` targets, `AppDelegate` L166 injects the reader, `AdapterRegistry.defaultAdapters()`, `RecallService.resumeCommand(for:)`.
- Exhaustive `SessionTool` switches in: `TranscriptParser` L218, `TranscriptModelScanner` L35, `TerminalController.buildResumeCommand` L333/348, `Session+Display` L213, `AgentBadgeSpec` L75, `SessionListViewModel` (L499, L519), `RecallService` L612.
- `ClaudeDesktopApp` is the precedent for a desktop-app deep link that `TerminalController.resume` checks before terminal dispatch.

**OpenCode facts (verified locally, desktop 2.4.4 / CLI v2.4.4):**
- DB: `~/.local/share/opencode/opencode.db` (WAL). Tables `session_v2`, `session_message` (`type` ∈ user/assistant/idle, `data` JSON, `seq`), `session_part` (`type` ∈ text/reasoning/tool, `data` JSON with `$.text`), `project`.
- `session_v2` columns used: `id` (`ses_…`), `parent_id`, `directory`, `title`, `model` (JSON `{id, providerID}`), `time_created/updated/busy/idle/archived` (ms), `idle_outcome`.
- Bundle ID `ai.opencode.desktop`, URL scheme `opencode`. The renderer's `parseDeepLink` accepts `opencode://session/<id>` with id `^ses[A-Za-z0-9._-]+$` (max 256), plus `open-project` / `new-session` (which ask the user to confirm, so we don't use them).
- CLI: `opencode [-s <session id>] [<directory>]` continues a session. The app bundles it at `Contents/Resources/opencode-cli`, but on this machine nothing is on PATH.
- No table records a pending permission prompt (`permission` holds saved rules), so a **waiting** state can't be derived. See Edge Cases.

## Proposed Changes

**Core: registry + reader (`OpenCode.swift`).** An `OpenCode` enum holding the bundle ID, `urlScheme`, `defaultDataRoot` (`~/.local/share/opencode`; honors `$XDG_DATA_HOME` if set in the app's env, which it usually isn't), `databaseURL`, `isValidSessionId`, `sessionDeepLink(id:)`, `openReadOnly`, `date(fromMillis:)`, and text extraction from message/part JSON. An `OpenCodeSessionReader` has the same shape as `OpenWebUIChatReader` (mtime signature cache, nil on failure).

**Core: shared polled-row sync.** Extract `PolledSession` (id, title, model, directory, createdAt, updatedAt, lastReadAt, lastAsk, lastReply, isGenerating, plus the `sessionStatus(now:)` currently on `OpenWebUIChat`) and turn `syncOpenWebUIChats` into `syncPolledSessions(_:tool:hostAppBundleId:hostAppName:now:)`. `OpenWebUIChat` gets a `polledSession` mapping (or becomes a typealias if the fields line up cleanly). Keep `syncOpenWebUIChats` as a thin wrapper so the existing 32 test references don't churn. Why not copy-paste the sync: it carries subtle rules (user-ended rows stay ended, `last_read_at` only moves forward, a failed read deletes nothing), and two copies would drift.

**View model.** Replace the single `openWebUIReader` with a list of polled sources: `[any PolledSessionSource]`, a small protocol with `tool`, host app, and `func sessions() -> [PolledSession]?`. Keep the `openWebUIReader:` init param as sugar, and add `openCodeReader:`. Title and model lookups go through one `polledSession(for:)`.

**Opening.** Add `.openCode` handling in `SessionAction.execute` beside Open WebUI's: if `env.appBundleURL(forBundleId: OpenCode.bundleId) != nil` and the id is valid, call `env.openURL(opencode://session/<id>)`. Otherwise go to the resume path with `buildResumeCommand` → `opencode -s <id>` and bundle id = `detectFrontmostTerminal`. `TerminalController.resume` + the clipboard fallback already handle the rest. Rows store `hostAppBundleId = OpenCode.bundleId`, so `resolveAppBundleId` has to skip it for the terminal fallback. Route explicitly in the new case and don't rely on it.

**Recall.** `OpenCodeAdapter` is modeled on `OpenWebUIAdapter`, registered in `defaultAdapters()`. `RecallService.resumeCommand` returns `"opencode -s <id>"`.

**Docs.** Add an "OpenCode (polled, no hooks)" section to `AGENTS.md` mirroring Open WebUI's, add a README compatibility row, and note in "Adding an LLM Tool" that polled tools implement `PolledSessionSource`.

### Complexity Assessment
**Medium-high.** About 14 files touched and 4–6 new ones. It mostly extends a pattern that already exists (Open WebUI), so the risk is concentrated in two places: (1) refactoring `syncOpenWebUIChats` into the shared sync, which could regress Open WebUI rows (the existing tests are the safety net), and (2) OpenCode's v2 schema, which is young (`session_v2` naming suggests churn) and verified against only one session on one version. The SQL for last ask/reply over `session_message` + `session_part` JSON is the trickiest new code. No new dependencies. GRDB is already used.

## Impact Analysis
- **New Files**: `Sources/SeshctlCore/OpenCode.swift`, `Sources/SeshctlCore/PolledSession.swift` (struct + `PolledSessionSource` protocol), `Sources/SeshctlRecall/Adapters/OpenCodeAdapter.swift`, `Tests/SeshctlCoreTests/OpenCodeTests.swift`, `Tests/SeshctlCoreTests/OpenCodeFixture.swift` (builds a temp DB with the real schema), `Tests/SeshctlRecallTests/Adapters/OpenCodeAdapterTests.swift`, `Tests/SeshctlUITests/OpenCodeIntegrationTests.swift`.
- **Modified Files**: `Session.swift` (`case openCode = "opencode"`), `Database+OpenWebUI.swift` → shared sync (consider renaming to `Database+PolledSessions.swift`), `OpenWebUI.swift` (map to `PolledSession`), `TranscriptParser.swift`, `TranscriptModelScanner.swift`, `TerminalController.swift` (resume binary `opencode`, verb `-s`), `SessionAction.swift`, `Session+Display.swift`, `AgentBadgeSpec.swift`, `SessionListViewModel.swift`, `AppDelegate.swift`, `AdapterRegistry.swift`, `RecallService.swift`, `SeshctlCLI.swift` (`--tool` help text), `README.md`, `AGENTS.md`.
- **Dependencies**: OpenCode's on-disk schema (external and unversioned for us; `migration` table available for diagnostics). Relies on `SystemEnvironment.appBundleURL/openURL`, `TerminalController.resume`, the recall `Adapter` protocol.
- **Similar Modules**: `OpenWebUIChatReader` / `OpenWebUIAdapter` (mirror these), `ClaudeDesktopApp` (desktop deep-link registry pattern), `syncOpenWebUIChats` (generalize; don't duplicate).

## Key Decisions
- **Poll the DB, no plugin hooks** (user choice). It covers desktop and TUI with one path, at the cost of no PID: a running TUI tab can't be focused, only reopened.
- **Enter opens the desktop app first** (user choice), via `opencode://session/<id>`. The terminal `opencode -s <id>` is the fallback when the app isn't installed.
- **History is in scope** (user choice).
- **Generalize the Open WebUI sync** rather than copy it (reuse audit).
- **Rows are top-level sessions only.** Subagent child sessions would flood the list.

## Implementation Steps

### Step 1: Extract the shared polled-session sync (refactor, no behavior change)
- [x] Create `Sources/SeshctlCore/PolledSession.swift`: `PolledSession` struct + `sessionStatus(now:)` + `sessionDirectory(fallbackName:)` + `generatingTimeout`/`activeWindow`; `PolledSessionSource` protocol (`tool`, `hostAppBundleId`, `hostAppName`, `sessions(now:) -> [PolledSession]?`).
- [x] Generalize `syncOpenWebUIChats` → `syncPolledSessions(_:tool:hostAppBundleId:hostAppName:now:)`; keep `syncOpenWebUIChats` as a wrapper.
- [x] Make `OpenWebUIChat` map to `PolledSession` and `OpenWebUIChatReader` conform to `PolledSessionSource`.
- [x] Run the full test suite: every Open WebUI test must pass unchanged.

### Step 2: Add `SessionTool.openCode` and fix exhaustive switches
- [x] `Session.swift`: `case openCode = "opencode"`.
- [x] Handle the new case in `TranscriptParser`, `TranscriptModelScanner` (nil), `Session+Display` ("OpenCode"), `AgentBadgeSpec`, `SessionListViewModel` switches, `RecallService.resumeCommand` (`opencode -s <id>`), `TerminalController.buildResumeCommand` (`opencode -s <id>`, launchArgs ignored), `SeshctlCLI` help.

### Step 3: OpenCode registry + reader
- [x] `Sources/SeshctlCore/OpenCode.swift`: registry (bundle ID, scheme, data root, DB URL, `isValidSessionId` `^ses[A-Za-z0-9._-]{1,253}$`, `sessionDeepLink`, `openReadOnly`, ms→Date, JSON text helpers).
- [x] `OpenCodeSessionReader: PolledSessionSource` with mtime-signature cache; query described in Architecture step 2; maps to `PolledSession` (title nil when blank; directory falls back to "OpenCode").
- [x] Log reads under `subsystem app.seshctl`, category `opencode`.

### Step 4: Wire into the view model and app
- [x] `SessionListViewModel`: `polledSources: [any PolledSessionSource]`, `syncPolledTools()` replacing `syncOpenWebUI()`, `polledById` + `polledSession(for:)` for title and model; add the `openCodeReader:` init param.
- [x] `AppDelegate`: inject `OpenCodeSessionReader()`.

### Step 5: Opening rows
- [x] `SessionAction.execute`: `.openCode` cases for active/inactive/recall targets → `openOpenCodeSession(id:)`: desktop deep link if installed, else resume `opencode -s <id>` via `TerminalController.resume` in `detectFrontmostTerminal()`, else clipboard.

### Step 6: History adapter
- [x] `Sources/SeshctlRecall/Adapters/OpenCodeAdapter.swift` (see Architecture step 7); register it in `AdapterRegistry.defaultAdapters()`.

### Step 7: Write tests
- [x] `Tests/SeshctlCoreTests/OpenCodeFixture.swift`: create a temp SQLite DB with the real `session_v2`/`session_message`/`session_part` DDL (copied from 2.4.4) and helpers to insert sessions, messages, and parts.
- [x] `OpenCodeTests`: reader returns top-level non-archived sessions only (child with `parent_id` excluded; archived excluded; >14 days excluded; limit honored).
- [x] Last ask = newest user `$.text`; last reply = text parts of the newest assistant message (reasoning/tool parts ignored); nil reply when the newest assistant has only tool parts.
- [x] Status: busy > idle → working; busy older than 10 min → idle/completed; idle < 1h → idle; > 1h → completed.
- [x] Model parsed from `$.id`; invalid ids (`../x`, `foo`) dropped; missing DB → nil; malformed DB → nil; unchanged mtime returns cached result without reopening.
- [x] `isValidSessionId` / `sessionDeepLink` accept `ses_dc119604dffeWZUDZGXqBGX5xb` and reject injection-shaped ids.
- [x] Shared sync (`PolledSessionSyncTests` or extended existing): OpenCode rows insert with `hostAppBundleId = ai.opencode.desktop`, update in place, stay user-ended until newer activity, delete when the session leaves the window, and never touch Open WebUI rows (and vice versa).
- [x] `OpenCodeAdapterTests`: indexes user + completed assistant text, skips incomplete assistant messages and reasoning/tool parts, reports titles, cursor round-trips and `>=` re-read doesn't duplicate, a missing DB keeps the cursor.
- [x] `OpenCodeIntegrationTests` (UI): Enter with the app installed opens `opencode://session/<id>`; without the app it runs a resume script containing `opencode -s <id>` in the frontmost terminal; a History result routes the same way; the VM shows the OpenCode title/model on rows.
- [x] `TerminalControllerTests`: `buildResumeCommand` for `.openCode`.
- [x] Run coverage; `OpenCode.swift` and the sync file must be ≥60%.

### Step 8: Docs
- [x] `AGENTS.md`: "OpenCode (polled, no hooks)" section; update "Adding an LLM Tool" to mention `PolledSessionSource`.
- [x] `README.md`: compatibility row (desktop + TUI; Enter opens the desktop app, else `opencode -s` in a terminal; no waiting state).

### Step 9: Manual verification
**Blocked on the implementing machine:** it had no OpenCode install (no `/Applications/OpenCode.app`, no `~/.local/share/opencode/`, no `opencode` on PATH), so none of these could be run. The fixture's DDL came from OpenCode's source at the 2.4.4 tag instead of a local database. Run these on a machine with OpenCode before relying on the feature.
- [ ] `make install`; chat in OpenCode desktop → row appears, dot pulses while generating, Enter opens the session in the app.
- [ ] Run `/Applications/OpenCode.app/Contents/Resources/opencode-cli` in Ghostty in a repo → confirm TUI sessions land in the same DB with the right `directory`, and appear as rows.
- [ ] Type a word from an OpenCode chat → History result; Enter opens it.

## Acceptance Criteria
- [ ] [test] OpenCode top-level sessions from `opencode.db` become `sessions` rows with tool `opencode`, title, model, directory, last ask/reply.
- [ ] [test] Status is working while busy, idle within 1h, completed after; subagent and archived sessions never appear.
- [ ] [test] Enter on an OpenCode row opens `opencode://session/<id>` when the app is installed, else `opencode -s <id>` in the frontmost terminal, else the clipboard.
- [ ] [test] History search returns OpenCode messages and titles; incomplete replies aren't indexed.
- [ ] [test] Existing Open WebUI tests pass unchanged after the sync refactor.
- [ ] [test] Unsafe session ids never reach a URL or shell command.
- [ ] [test-manual] A real desktop session and a real TUI session both show up and open correctly on OpenCode 2.4.4.

## Deviations from the plan (implementation notes)
- **Fixture DDL source.** Not copied from a local 2.4.4 database (none on the implementing machine); taken from `packages/core/src/database/schema.gen.ts` at the `v2.4.4` tag of `anomalyco/opencode`.
- **`session_part` has no `seq`.** Parts link to their message by `message_id` and are ordered by `ordinal`; the `(session_id, type, seq)` index is on `session_message`.
- **Inline parts.** With `experimental.part_rows` off (and on older messages) assistant parts are inline at `session_message.data → $.content[]`. Reader and adapter read part rows first, inline second.
- **Working timeout is measured from the last activity, not from `time_busy`.** Activity = newest of the session's times, its last messages' and the current reply's parts' `time_updated`. "Busy for less than 10 min" as written would have dropped any coding turn longer than 10 minutes to idle mid-run.
- **The model pill shows the id as stored**, not through `TranscriptModelScanner.displayName`. The plan assumed `gpt-oss:20b` passes through unchanged; it comes out as `GPT-oss:20b`.
- **History skips subagent sessions** (`parent_id` set), like rows do: their `user` message is the parent agent's prompt.
- **A pending prompt hides the previous reply.** When the newest `user` message is newer than the newest `assistant` message, `lastReply` is nil so the row shows the prompt.
- **`PolledSession.directory` is already resolved** by each reader (falls back to the app's name), so there's no `sessionDirectory(fallbackName:)`.
- **Bundled `opencode-cli` fallback not added.** The terminal path only runs when the desktop app is absent, and then the bundled CLI is absent too.

## Edge Cases
- **No waiting state.** Permission prompts aren't persisted in the DB, so a session blocked on a permission shows as working (busy, not idle) until the 10-min timeout. Document it. Revisit if the server's HTTP API (`opencode api`, password in `~/.config/opencode/service.json`) proves worth querying later. That's out of scope here.
- **OpenCode not installed / DB missing** → reader returns nil, no rows touched, adapter keeps its cursor.
- **Schema drift** (OpenCode renames `session_v2`) → query throws → nil → rows frozen rather than deleted; the log under category `opencode` says why. AGENTS.md tells future debuggers to check `sqlite3 -readonly opencode.db '.schema session_v2'` first.
- **App quit mid-generation** leaves `time_busy > time_idle` → working caps at 10 min, then idle/completed.
- **`opencode` not on PATH** (true on this machine) → the terminal fallback types `opencode -s …` and the shell reports command-not-found. Acceptable, since this path only runs when the desktop app (which bundles the CLI) is absent, and TUI-only users installed `opencode` on PATH. Optionally fall back to the bundled `opencode-cli` path if it exists.
- **Desktop app running a different server** (`--server`): the deep link searches "the app's own server, else the first other server that has it", per the app's own comment. Nothing extra needed.
- **Session directory deleted** → the desktop deep link still works; the terminal fallback fails the directory check → clipboard.
