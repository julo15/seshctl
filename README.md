# Seshctl

A macOS session manager for terminal-based workflows. Tracks coding sessions across Terminal.app, iTerm2, VS Code, Cursor, Warp, Ghostty, and cmux, with a native menu bar app and CLI.

![Seshctl session panel](docs/screenshot.png)

## Requirements

- macOS 13+
- Optional: [jq](https://jqlang.github.io/jq/) — used by the standalone `seshctl-uninstall` fallback for robust JSON edits

## Install

1. Grab the latest `Seshctl-X.Y.Z.dmg` from the [releases page](https://github.com/julo15/seshctl/releases/latest).
2. Open the DMG and drag `Seshctl.app` to `/Applications`.
3. **First launch only** — Seshctl is self-signed (not yet notarized with an Apple Developer ID), so the first time you double-click it macOS will block it with *"Apple could not verify 'Seshctl' is free of malware"*. Unblock with one of:
   - **System Settings → Privacy & Security**, scroll to the bottom, click **Open Anyway** next to the "Seshctl was blocked" row, then re-launch Seshctl and confirm the second prompt.
   - Or run `xattr -d com.apple.quarantine /Applications/Seshctl.app` in Terminal, then double-click.

   After this once, future launches and Sparkle auto-updates are silent — macOS remembers the bypass per signing identity.
4. Grant Accessibility when prompted on first launch — the system permission window can open behind the active app, so Cmd+Tab if you don't see it.

The app auto-updates over Sparkle. You can also trigger a check from the menu-bar gear → **About** → **Check for Updates…**.

### Migrating from 0.3.0

0.3.0 doesn't bundle the auto-updater, so the one-time transition to 0.4.0 is manual. From here on every release lands inside the app with a one-click **Install Update** prompt.

1. Quit Seshctl (menu-bar icon → Quit, or `pkill -f SeshctlApp`).
2. Download the latest DMG from the [releases page](https://github.com/julo15/seshctl/releases/latest).
3. Open the DMG and drag `Seshctl.app` over `/Applications` (replace the existing one).
4. Unblock the first launch — see step 3 of [Install](#install) above (System Settings → Privacy & Security → Open Anyway, or `xattr -d com.apple.quarantine /Applications/Seshctl.app`).
5. Press **Cmd+Shift+S** to confirm the panel comes up.

Existing Automation, Accessibility, and claude.ai grants persist — same signing identity, so TCC carries them across. The welcome panel won't reappear; the launch-time reconciler silently refreshes the CLI symlink, hooks, and editor extensions.

## Usage

Press **Cmd+Shift+S** to toggle the session panel.

### Session list

- **j / k** or **Arrow keys** — navigate sessions
- **gg** — jump to top
- **G** — jump to bottom
- **Enter** — focus the selected session's terminal, or the session itself if it runs in the Claude desktop app (or open a cloud-only session in the Claude desktop app, or on claude.ai if the app isn't installed)
- **w** — open the selected session in the Claude desktop app (or on claude.ai if the app isn't installed). On a bridged row this picks the web half of the pair instead of the terminal
- **f** — fork the selected Claude session into a new branched session in a new tab (then **y** to confirm, **n** to cancel)
- **o** — open session detail view
- **x** — kill session process (then **y** to confirm, **n** to cancel)
- **u** — mark the selected session as read
- **U** — mark all sessions as read (then **y** to confirm, **n** to cancel)
- **r** — cycle the source filter: all → local only → cloud only → all
- **v** — toggle list/tree view
- **t** — suggest a title for the selected session, describing what it's doing now (takes a few seconds). Press **y** to use it, **n** or **Esc** to keep the current title, **t** for another. A picked title sticks to the conversation across resumes and restarts. Runs Claude Haiku through your `claude` CLI, so it uses your Claude plan
- **c** — show closed sessions, one per conversation; **Enter** reopens the selected one, **/** narrows, **Esc** or **q** goes back (press again to close the panel)
- **h / l** — in tree mode, jump to previous/next group
- **/** — search: filters the panel's sessions as you type, and searches every saved transcript message in the **History** section. Words match as prefixes, all must match, and `"quoted text"` is an exact phrase. A result whose transcript Claude Code has deleted says "transcript deleted"; **Enter** shows what search history kept
- **?** — open the keyboard help popover
- **q** or **Esc** — dismiss the panel

### Keeping the panel open

By default the panel behaves like Spotlight: it floats above everything and dismisses itself as soon as you focus another window. Two settings under **⋯ → Appearance** change that:

| Setting | Effect |
|---|---|
| **Keep panel open** | The panel stops dismissing when it loses focus, so you can park it on a spare monitor as an always-on dashboard. **Cmd+Shift+S** then brings it forward when it doesn't have focus, and hides it only when it does. Seshctl also shows in the Dock and Cmd+Tab while this is on. |
| **Always in front** | Holds the open panel above every other window. Off lets other windows cover it, like an ordinary window. Only applies with **Keep panel open** on — a transient panel is always in front. |

Drag the panel's edges to resize it; the size is remembered. A kept-open panel also stays where you park it, including which display. A transient panel always opens centered on the active screen, so after you turn **Keep panel open** off and on again, park it again.

**Esc** and **q** still hide a kept-open panel. It dims slightly whenever it doesn't have keyboard focus, so you can tell whether your keystrokes go to Seshctl.

With **Keep panel open** on, Seshctl appears in the Dock and in Cmd+Tab, and switching to it shows (or focuses) the panel. Turn it off and Seshctl goes back to a menu-bar-only app.

### Session detail

- **j / k** or **Arrow keys** — scroll line by line
- **gg** — jump to top
- **G** — jump to bottom
- **Ctrl+d / Ctrl+u** — half-page down/up
- **Ctrl+f / Ctrl+b** — full page down/up
- **q** or **Esc** — back to list

## Codex on connected machines

Add the other machine in the ChatGPT desktop app’s **Connections** settings. Seshctl reads the desktop app’s local catalog automatically. No Seshctl installation on the other machine is required.

- Press **r** to cycle to remote only. **Enter** opens the thread on its original host in the desktop app.
- Threads with activity in the last hour appear in the main list. Press **c** for older threads or **/** to search titles, folders and branches across the latest 50 remote threads.
- In compact mode a small cloud appears beside the title. In stacked and two-column layouts it appears beside the branch when one is available. The catalog provides last activity but no live working or waiting status. Updates depend on the desktop app syncing the connection.

## Claude remote sessions

Seshctl can list Claude Code sessions hosted on claude.ai (Cowork) alongside local ones, and pair a local CLI with its claude.ai counterpart so Enter focuses the terminal. Connecting is a one-time manual flow:

1. Open the panel (**Cmd+Shift+S**) → click **⋯** in the header (or **Cmd+,**) to open Settings.
2. Click **Connect…**. A sign-in window opens on `claude.ai/login`.
3. **Sign in with email, not Google** — the embedded WebView blocks Google's flow. Enter your email to request a magic link.
4. The magic link opens in your default browser, not the sheet. Instead, **right-click → Copy Link Address** in your mail client.
5. Paste the URL into the **Paste magic-link URL** field at the top of the sheet and press Enter. Auth completes and the sheet dismisses.

Once connected, remote sessions appear with a cloud glyph. Each remote row previews the latest assistant message, refreshed every 30 seconds. The connection lasts until the cookie expires (~28 days) or you click **Disconnect**.

### Bridged sessions: local or web

A CLI session started with `/remote-control` is *bridged* — it exists both in your terminal and on claude.ai. Seshctl pairs the two and shows them as one row marked with a laptop **and** a cloud glyph, so the pair never appears twice.

Either half is one keystroke away:

- **Enter** focuses the local terminal.
- **w** opens the session on claude.ai. Clicking the row's cloud glyph does the same thing. If the Claude desktop app is installed, the session opens there instead of in a browser (see [Browsers](#browsers)).

Unbridged rows ignore **w** — a local-only session has nothing to open on the web, and a cloud-only row already opens with Enter.

Accounts with Google-only sign-in: add an email/password or passkey on claude.ai first, then use that here.

## Compatibility

### LLM tools

| Tool | Hooks | Transcript | Notes |
|---|---|---|---|
| Claude Code | Full | Full | Bridged claude.ai sessions show as a single row with a cloud glyph; **Enter** opens the terminal, **w** opens claude.ai (in the Claude desktop app when it's installed) |
| Codex | Full locally | Local only | [Connected machines](#codex-on-connected-machines) use the desktop catalog. Hooks stay inert until you approve them once — see [Codex hook trust](#codex-hook-trust) |
| Cursor (1.7+) | Full | None | Workspace focus works out of the box; chat-thread focus needs the bundled companion extension (auto-installed from the in-app **Editor Integrations** window) |
| Gemini | None | None | CLI-only tracking via `seshctl-cli start --tool gemini` |
| Open WebUI (desktop app) | None (polled) | Search only | The 20 most recent chats from the last 14 days appear as rows, and every chat is found by History search. **Enter** opens the chat in the desktop app when the app registers `openwebui://` links. Older desktop builds can't be told to open a chat, so Enter opens it at `http://127.0.0.1:<port>/c/<id>` in your browser instead (sign in to the web UI there once). If the app isn't running, Enter launches it first and opens the chat once its server is up. Docker installs aren't supported: their database is inside the container |
| OpenCode (desktop app and TUI) | None (polled) | Search only | The 20 most recent sessions from the last 14 days appear as rows, and every session is found by History search. Subagent and archived sessions aren't listed. **Enter** opens the session in the OpenCode desktop app when it's installed. Without the app, Enter runs `opencode -s <id>` in a new tab of your frontmost terminal, so a TUI session that's still open isn't focused, it's reopened. There's no waiting state: a session blocked on a permission prompt shows as working |

#### Codex hook trust

Codex gates hooks behind a one-time trust prompt. After seshctl installs (or upgrades) its hooks, the next `codex` launch shows **Hooks need review** and the hooks do **not** run until you accept:

```
Hooks need review
1 hook is new or changed.
Hooks can run outside the sandbox after you trust them.

  Trust all and continue
  Review hooks
  Continue without trusting (hooks won't run)
```

Pick **Trust all and continue** (or review first). Until you do, local Codex sessions won’t appear in Seshctl. Remote threads sync independently through the desktop app.

This re-fires whenever the hook scripts change, because Codex tracks them as *"Modified since last trusted"*. seshctl rewrites its scripts on every install, so expect the prompt again after a seshctl upgrade that touches them.

### Terminal apps

| App | Focusing | Notes |
|---|---|---|
| Terminal.app | Full | TTY-based tab matching |
| iTerm2 | Full | TTY-based tab matching, not extensively tested |
| Ghostty | Full | TTY-based surface matching on Ghostty builds that expose `tty` (resolves split panes); terminal-ID matching on stable 1.3.x; resume via surface configuration |
| Warp | Full | DB-assisted tab matching; resume via keystroke simulation. No split-pane support |
| cmux | Full | Two-level focus (workspace + surface). Same-pane fork requires opt-in — see [cmux setup](#cmux-setup) |
| VS Code | Full | Companion extension auto-installed from **Editor Integrations** |
| Cursor | Full | Companion extension auto-installed from **Editor Integrations** |
| Claude desktop app | Full | Code sessions started in the app's Code tab focus, or reopen if closed, via an undocumented `claude://` deep link. Fork copies the command to the clipboard |
| Conductor.build | None | No AppleScript / URI / extension API exposed |
| Other | Basic | Window-name matching via System Events fallback |

The first time Seshctl focuses a session in an AppleScript-driven terminal or browser, macOS prompts for Automation permission for that target. Grants persist across updates — same code-signing identity, so TCC caches each grant by signature.

#### cmux setup

cmux's in-pane fork drives cmux's CLI over a Unix socket gated by `socketControlMode: "cmuxOnly"` by default. SeshctlApp isn't a descendant of the cmux GUI process, so the default mode blocks it and fork silently falls through to opening a new workspace.

To enable in-pane fork, edit `~/.config/cmux/cmux.json`:

```jsonc
{
  "$schema": "https://raw.githubusercontent.com/manaflow-ai/cmux/main/web/data/cmux.schema.json",
  "schemaVersion": 1,
  "automation": {
    "socketControlMode": "automation"
  }
}
```

Restart cmux. `automation` keeps the socket at `0600` (only your user can connect) and disables the ancestry check — the recommended mode.

Verify:

```sh
ls -la ~/Library/Application\ Support/cmux/cmux.sock
# expect: srw------- (automation) or srw-rw-rw- (allowAll)
env -i HOME=$HOME PATH=$PATH /Applications/cmux.app/Contents/Resources/bin/cmux ping
# expect: PONG
```

### Browsers

If the [Claude desktop app](https://claude.ai/download) is installed, remote Claude sessions (Enter on a cloud row, **w** on a bridged row) open inside it instead of a browser. This uses an undocumented `claude://` deep link, so a future desktop update could break it; uninstalling the app restores the browser behavior below.

Without the desktop app, Seshctl reuses a single tab when flipping between remote Claude sessions across these browsers (falls back to opening a new tab in your default browser if no match is found).

| Browser | Focus existing tab | Notes |
|---|---|---|
| Chrome | ✅ | AppleScript |
| Arc | ✅ | Multi-window focus uses Accessibility `AXRaise` — without the grant, the right tab is selected but the wrong window may stay frontmost |
| Safari | ✅ | AppleScript |

## Uninstall

From the menu-bar icon (or the **⋯** menu in the panel) → **Uninstall Seshctl…**. Tick **Also delete session history** if you want the DB removed. Then drag `Seshctl.app` to Trash. The CLI symlink, hook entries, standalone uninstaller, install marker, and Codex `[features].hooks` flag all clean up automatically.

Terminal equivalents (same cleanup):
- `seshctl uninstall` (add `--delete-history` for the DB)
- `seshctl-uninstall` (real file in `~/.local/bin/` — survives even if you trashed the app first)

If you just drag-to-trash and forget: hook scripts no-op when `seshctl-cli` isn't on PATH, and self-clean from settings after 5 consecutive misses. The user data DB at `~/.local/share/seshctl/seshctl.db` stays — remove manually if you don't want it.

## Development

```sh
make install        # build + sign + install into /Applications and re-launch (canonical dev loop)
make test           # run all tests
make kill-build     # force-kill stale SwiftPM processes if a build hangs
make help           # see all available commands
```

`make install` is the canonical inner loop: it rebuilds the universal binary, signs it with the self-signed cert (run `make cert-setup` once if you haven't), and AppDelegate's launch-time reconciler refreshes the CLI symlink, the standalone uninstaller, and hook registrations automatically.

For cutting releases, see [`docs/release.md`](docs/release.md). For codebase conventions and how to add new LLM tools, terminal apps, or browsers, see [`AGENTS.md`](AGENTS.md).
