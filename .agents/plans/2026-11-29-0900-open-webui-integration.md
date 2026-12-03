# Open WebUI integration: live rows + History search

Status: in progress on `julo/open-webui`.

## Goal

Open WebUI chats (desktop app, `com.openwebui.desktop`) show up in the panel as rows and are found by History search. Enter opens the chat.

## Facts the design rests on

- Data: `~/Library/Application Support/open-webui/data/webui.db`, SQLite in WAL mode (server 0.13.5, desktop 0.1.4). Tables `chat` (id, title, created_at/updated_at in epoch seconds, archived, last_read_at, current_message_id, `chat` JSON with `models`, `working_directory`) and `chat_message` (id, chat_id, role, parent_id, `content` as a JSON string, model_id, done, created_at/updated_at).
- No hooks, no process per chat. State has to be polled.
- The desktop app has no URL scheme. Its `second-instance` handler only raises the window, and its IPC can't navigate the embedded webview. The only way to open a specific chat is the web UI: `http://127.0.0.1:<port>/c/<id>` (port from the desktop app's `config.json` `localServer.port`, default 8080). Needs a one-time browser sign-in.
- Docker installs keep the DB inside a container volume, which we can't read from macOS. Desktop app only, for now.

## Design

1. **`SessionTool.openWebUI` (`"openwebui"`).** Fill every exhaustive switch: no transcript, no resume command, display name "Open WebUI", letter badge.
2. **`OpenWebUI` registry + `OpenWebUIChatReader` (SeshctlCore).** Read-only GRDB connection, opened only when the db/wal mtime changes. One query per read: recent non-archived chats (14 days, the 20 newest; was 100 until review), joined to the current leaf message and its parent for last ask / last reply / model / generating.
3. **Rows are ordinary `Session` rows.** `Database.syncOpenWebUIChats` keeps exactly one row per chat (`conversation_id` = chat id, `pid` nil so the reaper ignores it), only writes on change, and deletes rows for chats that left the window. Status: working while the leaf assistant message is not done (and was updated in the last 10 min), idle for an hour after the last activity, completed after that. A row the user ended with `x` stays ended until the chat has new activity. `lastReadAt` honours Open WebUI's own `last_read_at`.
4. **`SessionListViewModel.refresh()`** syncs before `listSessions`, and fills `titlesById` / `modelsById` from the reader's chats. The reader is injected (nil in tests), passed by `AppDelegate`.
5. **Enter** (live row, closed row, History row) → `SessionAction` opens the chat URL through the existing `openRemote` browser path (managed-tab reuse). Invalid id → raise the desktop app.
6. **History: `OpenWebUIAdapter` (SeshctlRecall).** Cursor `{messageUpdatedAt, chatUpdatedAt}`. Indexes user messages and finished assistant messages with `updated_at >= cursor` (dedup on text hash makes the overlap harmless), and reports chat titles (skipping the "New Chat" placeholder).
7. Docs: AGENTS.md section, README compatibility row.

## Not in v1

- Detail view transcript for Open WebUI rows (falls back to the index rebuild).
- Docker / pip installs, multi-user DBs, `chat.chat.history` (pre-`chat_message`) versions.
- Opening inside the desktop app (no route exists).

## Tests

Reader + adapter against a fixture DB built in the test with the real schema subset; `syncOpenWebUIChats` status/unread/ended/delete rules; SessionAction routing for live and History rows; VM titles/models.
