import AppKit
import ApplicationServices
import KeyboardShortcuts
import SeshctlCore
import SeshctlRecall
import SeshctlUI
import Sparkle
import SwiftUI

extension KeyboardShortcuts.Name {
    static let togglePanel = Self("togglePanel", default: .init(.s, modifiers: [.command, .shift]))
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: FloatingPanel?
    /// When this launch finished. Activations within `launchActivationGrace`
    /// of it are the launch's own (including at login), and must not open the
    /// panel over whatever the user is doing at boot. Time-boxed rather than
    /// "the first activation", so a launch that never activates the app can't
    /// swallow the user's first real Cmd+Tab instead.
    private var launchedAt = Date.distantPast
    nonisolated static let launchActivationGrace: TimeInterval = 2
    private var viewModel: SessionListViewModel?
    private var connectionStore: ClaudeCodeConnectionStore?
    private var navigationState = NavigationState()
    private var pendingG = false
    // Held key-repeat fires every ~33 ms but each scroll synchronously
    // materializes a viewport's worth of rows (each one re-parses markdown
    // through cmark-gfm — no cache). At ~70 ms per burst the events queue
    // faster than they drain and the main thread pegs. The throttle caps
    // accepted scrolls so the run loop has breathing room between bursts.
    // Interval + animation duration live on `KeyboardScrollTiming` so the
    // animation-shorter-than-throttle invariant is visible in one place.
    private var detailScrollThrottle = ScrollThrottle(minInterval: KeyboardScrollTiming.throttleMinInterval)
    private let remoteBrowserCoordinator = RemoteBrowserCoordinator()

    // Timestamp of the most recent panel close (any path: click-outside,
    // Esc/toggle-off, or losing key focus when a transcript link opens a
    // browser — that last case closes via `FloatingPanel.resignKey` → the
    // `onDismiss` closure, not an explicit call here). Used by `togglePanel()`
    // to decide whether a reopen is a quick round-trip — in which case an open
    // transcript (and its scroll position) is preserved — versus a fresh
    // glance, where we drop back to the list.
    private var lastPanelCloseAt: Date?
    // How long after closing the panel a reopen still counts as "coming right
    // back," preserving the open transcript instead of resetting to the list.
    // Sized to cover reading a linked page; tune freely. (Deliberately longer
    // than `inboxBurstWindow` (10s) / `focusMemoryWindow` (30s) — those gate
    // momentary close/reopen flicker, whereas this spans an off-app detour.)
    private static let detailPreserveWindow: TimeInterval = 180

    /// Whether a reopen counts as "coming right back" — i.e. close to enough to
    /// the last close (`lastCloseAt`) to preserve the open transcript instead of
    /// resetting to the list. Pure + injectable so the window boundary is
    /// unit-testable without a real clock (mirrors
    /// `SessionListViewModel.applyInboxAwareResetIfNeeded(now:burstWindow:)`).
    nonisolated static func shouldPreserveDetail(lastCloseAt: Date?, now: Date, window: TimeInterval) -> Bool {
        guard let lastCloseAt else { return false }
        return now.timeIntervalSince(lastCloseAt) <= window
    }

    // Menu-bar status item. Visibility is driven by the
    // `AppearanceDefaults.showStatusBarIconKey` preference (default on); see
    // `reconcileStatusItemVisibility()`. The Show/Hide menu item is held
    // weakly so `menuWillOpen` can update its title to reflect current panel
    // visibility.
    private var statusItem: NSStatusItem?
    private weak var toggleItem: NSMenuItem?

    // Token for the UserDefaults observer that reconciles status item
    // visibility when the toggle in SettingsPopover flips. AppDelegate's
    // lifetime is process-scope so we don't bother removing it on deinit
    // (see the comment near the bottom of the class).
    private var defaultsObserver: NSObjectProtocol?

    // Sparkle's standard updater controller. Drives automatic update checks
    // (on launch + every 24h per `SUEnableAutomaticChecks` in Info.plist) and
    // serves the "Check for Updates…" menu action. Retained for the process
    // lifetime; the controller owns its own background timer.
    private var updaterController: SPUStandardUpdaterController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchedAt = Date()
        // Menu-bar agent by default: no Dock icon, no Cmd+Tab entry. Matches
        // `LSUIElement` in Info.plist. `reconcileKeepOpenMode()` switches to
        // `.regular` while "Keep panel open" is on — see
        // `activationPolicy(keepOpen:)`.
        NSApp.setActivationPolicy(.accessory)

        // First-launch installer. Only triggered when running from a `.app`
        // bundle (DMG install path). Skipped during `swift run SeshctlApp` and
        // dev-mode `make install` so we don't interfere with the existing dev
        // flow. Runs before the Accessibility prompt so a user who picks
        // "Quit" on the welcome panel doesn't get a second permission dialog
        // on the way out.
        //
        // The return value tells us whether a fresh install just completed
        // *on this launch*. When true we suppress the panel auto-show at the
        // end of this method so the system's Accessibility permission prompt
        // (kicked off asynchronously by `AXIsProcessTrustedWithOptions`
        // below) isn't covered by our `.floating`-level panel. The user can
        // still bring up the panel via the global hotkey or menu bar item
        // whenever they're ready.
        let didJustInstall = runFirstLaunchInstallerIfNeeded()

        // Sparkle auto-updates. SUFeedURL, SUPublicEDKey, and
        // SUEnableAutomaticChecks live in Resources/Info.plist. With
        // startingUpdater: true the controller's background scheduler fires
        // immediately on launch and again every 24h while the app runs;
        // SettingsPopover's "Check for Updates…" button calls
        // updaterController.checkForUpdates(_:) on demand. Pre-Phase-1B we're
        // still self-signed — Sparkle's EdDSA signature is independent of
        // Apple's code signature, so it works without notarization.
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )

        // Silent refresh of the bundled editor extension — only acts on editors that
        // already have julo15.seshctl installed at a stale version. Background queue
        // so we don't block launch; results go to ~/Library/Logs/Seshctl/install.log.
        refreshEditorExtensionsInBackground()

        // Request Accessibility permission. Needed for `System Events`
        // AXRaise calls in BrowserController (used to bring the matched
        // browser window forward for remote Claude sessions when multiple
        // browser windows are open). macOS shows the system prompt only on
        // the first launch where the app isn't yet trusted; subsequent
        // launches no-op. Missing permission isn't fatal — AXRaise is
        // wrapped in try and degrades to "wrong window stays front".
        //
        // Hardcoded literal instead of `kAXTrustedCheckOptionPrompt` so the
        // call sidesteps Swift 6 strict-concurrency complaints about C
        // globals imported as `var`. The underlying CFString is stable.
        let promptOptions = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(promptOptions)


        // One-shot UserDefaults migrations: the repo-color-coding toggle key
        // rename, and the stacked-layout boolean → the Row layout picker.
        AppearanceDefaults.migrateLegacyKey()
        AppearanceDefaults.migrateRowLayout()

        // Set up database and view model
        do {
            let path = NSString(
                string: "~/.local/share/seshctl/seshctl.db"
            ).expandingTildeInPath
            let db = try SeshctlDatabase(path: path)

            // Wire RecallService to the shared database. Must happen before
            // the first SessionListViewModel.executeRecallSearch call —
            // RecallService.keywordSearch() throws if configure() was never called.
            RecallService.configure(database: db)

            // Store new message text in the History index now, off the main
            // actor and at low priority, so the first search doesn't pay
            // for it. After an upgrade that resets an adapter's cursor that
            // is a re-read of every transcript. Text phase only: no CoreML.
            Task.detached(priority: .utility) {
                await RecallService.warmTextIndex()
            }

            let vm = SessionListViewModel(database: db, defaults: .standard, openWebUIReader: OpenWebUIChatReader(), openCodeReader: OpenCodeSessionReader())
            viewModel = vm

            // Claude Code (cloud) connection store. Cookies live in
            // NSHTTPCookieStorage.shared — the sign-in sheet mirrors WebView
            // cookies there because WKWebsiteDataStore does not reliably
            // persist across launches for SwiftPM bare executables.
            let cookieSource = ClosureCookieSource {
                HTTPCookieStorage.shared.cookies ?? []
            }
            let fetcher = RemoteClaudeCodeFetcher(cookieSource: cookieSource, database: db)
            let store = ClaudeCodeConnectionStore(database: db, fetcher: fetcher)
            connectionStore = store
            store.startPeriodicFetching()

            let nav = navigationState

            // Create panel with root view that switches between list and detail
            let rootView = RootView(
                navigationState: nav,
                listViewModel: vm,
                connectionStore: store,
                onOpenSelected: { [weak self] in
                    // Same path as Enter, so a click opens local, remote and
                    // History rows alike.
                    guard let self, let vm = self.viewModel else { return }
                    self.executeSessionAction(vm: vm)
                },
                onOpenDetail: { [weak nav] session in
                    nav?.openDetail(for: session)
                },
                onOpenWeb: { [weak self] session in
                    guard let self, let remote = vm.bridgedRemote(for: session) else { return }
                    vm.markSessionRead(session)
                    // Remember the clicked row, not `rememberSelectedRow()` —
                    // a click can land on a row other than the selected one.
                    vm.rememberFocusedSession(session)
                    self.dispatch(.openRemote(remote.webUrl), vm: vm)
                },
                onOpenRecallDetail: { [weak nav] result, session in
                    nav?.openDetail(for: result, session: session)
                },
                onUninstall: { [weak self] in self?.runUninstallFlow() },
                onOpenIntegrations: { IntegrationsWindowController.shared.showWindow(nil) },
                onCheckForUpdates: { [weak self] in self?.checkForUpdates() },
                onQuit: { NSApp.terminate(nil) }
            )

            let panelRef = FloatingPanel(rootView: rootView)
            panel = panelRef

            // Keyboard navigation
            panelRef.onKeyDown = { [weak self] keyCode, chars, modifiers in
                self?.handleKey(keyCode: keyCode, chars: chars, modifiers: modifiers)
            }

            // Stop polling when panel is dismissed via click-outside
            panelRef.onDismiss = { [weak self] in
                self?.lastPanelCloseAt = Date()
                self?.viewModel?.recordPanelClose()
                self?.viewModel?.panelDidHide()
            }

            // Rows reorder only while the panel isn't in use. A transient
            // panel is in use for as long as it's shown; a pinned one goes
            // live again whenever it sits unfocused and unhovered.
            panelRef.onInteractionChange = { [weak self, weak panelRef] in
                guard let panelRef, panelRef.isVisible else { return }
                self?.viewModel?.setOrderFrozen(panelRef.isInUse)
            }

            // Apply the persisted "Keep panel open" mode before the panel is
            // ever shown, so a pinned panel doesn't flash at `.floating` level.
            reconcileKeepOpenMode(atLaunch: true)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Seshctl failed to start"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        // Register global hotkey
        KeyboardShortcuts.onKeyUp(for: .togglePanel) { [weak self] in
            self?.togglePanel()
        }

        // Menu-bar status item. Set up after the panel/database exist so the
        // Show/Hide and Uninstall actions have something to operate on.
        setupStatusItem()
        observeStatusItemPreference()

        // Show panel on launch — but only when we didn't just run the
        // first-launch installer. Right after install macOS asynchronously
        // surfaces the Accessibility permission prompt; our floating panel
        // would otherwise pop up on top of it. The successful install dialog
        // is itself the confirmation the user needs.
        if didJustInstall {
            // Fresh install just completed. Skip the panel auto-show (the Accessibility
            // prompt would be hidden by our floating-level panel anyway) and instead
            // open the Editor Integrations window so the user can install the VS Code /
            // Cursor companion extension if they want it.
            IntegrationsWindowController.shared.showWindow(nil)
        } else {
            showPanel()
        }
    }

    /// Whether acting on a session (focus / resume / fork / open remote) should
    /// also dismiss the panel. Pure + static to match `shouldPreserveDetail`.
    ///
    /// Transient mode says yes: picking a session means "take me there", and the
    /// Spotlight-style panel gets out of the way. A *pinned* panel says no — a
    /// dashboard that vanishes every time you jump to a session isn't a
    /// dashboard. Explicit dismissals (Esc, `q`, the hotkey) are unaffected;
    /// they route through `dismissPanel()` directly.
    nonisolated static func shouldAutoDismissAfterAction(keepOpen: Bool) -> Bool {
        !keepOpen
    }

    /// Auto-dismiss hook handed to `SessionAction.execute`. Distinct from
    /// `dismissPanel()` so a pinned panel survives the action.
    private func dismissPanelAfterAction() {
        guard Self.shouldAutoDismissAfterAction(keepOpen: panel?.keepOpen ?? false) else { return }
        dismissPanel()
    }

    private func dismissPanel() {
        panel?.orderOut(nil)
        lastPanelCloseAt = Date()
        viewModel?.recordPanelClose()
        viewModel?.panelDidHide()
    }

    private func togglePanel() {
        // Keep-open mode: the panel normally sits visible on another screen
        // without key focus, so the hotkey's job is to bring it forward. Hiding
        // is reserved for when it already has focus — otherwise Cmd+Shift+S
        // could never reach a panel the user can see but isn't typing into.
        guard let panel else { return }
        switch Self.toggleAction(keepOpen: panel.keepOpen, isVisible: panel.isVisible, isKey: panel.isKeyWindow) {
        case .focus:
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        case .hide:
            viewModel?.exitSearch()
            dismissPanel()
        case .show:
            showPanel()
        }
    }

    enum PanelToggleAction: Equatable { case show, hide, focus }

    /// What the hotkey / status item does to the panel. Pure + static for
    /// testing. A pinned panel normally sits visible on another screen without
    /// key focus, so the toggle brings it forward; hiding is reserved for when
    /// it already has focus — otherwise the hotkey could never reach a panel
    /// the user can see but isn't typing into.
    nonisolated static func toggleAction(keepOpen: Bool, isVisible: Bool, isKey: Bool) -> PanelToggleAction {
        guard isVisible else { return .show }
        return (keepOpen && !isKey) ? .focus : .hide
    }

    /// Shared with the status item's Show/Hide title so the label never says
    /// "Hide" for a pinned panel the toggle would only bring forward.
    private var toggleWouldHide: Bool {
        guard let panel else { return false }
        return Self.toggleAction(keepOpen: panel.keepOpen, isVisible: panel.isVisible, isKey: panel.isKeyWindow) == .hide
    }

    /// The one path that brings a hidden panel up — hotkey, status item, Dock
    /// click, Cmd+Tab and the keep-open toggle all land here. Show-only, never
    /// a toggle: activating an app must never be the gesture that hides it.
    private func showPanel() {
        guard let panel, !panel.isVisible else { return }
        panel.centerOnScreen()
        panel.makeKeyAndOrderFront(nil)
        viewModel?.exitSearch()
        viewModel?.exitRecentsMode()
        viewModel?.applyInboxAwareResetIfNeeded()
        viewModel?.panelDidShow()
        viewModel?.resetSelection()
        // Return to list when reopening — but keep an open transcript (and
        // its scroll position, which the persistent panel view retains) if
        // the panel is reopened soon after closing. This makes "open a link
        // from a transcript, read it, come back" land you where you were
        // rather than at the list. Beyond the window, a reopen is treated
        // as a fresh glance and resets to the list.
        let cameRightBack = Self.shouldPreserveDetail(
            lastCloseAt: lastPanelCloseAt, now: Date(), window: Self.detailPreserveWindow)
        if navigationState.screen == .detail && !cameRightBack {
            navigationState.backToList()
        }
    }

    private func handleKey(keyCode: UInt16, chars: String?, modifiers: NSEvent.ModifierFlags) {
        guard let vm = viewModel else { return }

        // Cmd+Q — quit the app. The panel intercepts all keys, so without this
        // the standard Quit shortcut would never reach NSApp. Placed before
        // every other handler so it can't be shadowed by view-state logic.
        if modifiers.contains(.command), chars == "q" {
            NSApp.terminate(nil)
            return
        }

        // Route to detail handler if in detail view
        if let detailVM = navigationState.detailViewModel, navigationState.screen == .detail {
            handleDetailKey(keyCode: keyCode, chars: chars, modifiers: modifiers, vm: detailVM)
            return
        }

        // Cmd+Up → top, Cmd+Down → bottom (works in all modes)
        if modifiers.contains(.command) {
            if keyCode == 126 { vm.moveToTop(); return }
            if keyCode == 125 { vm.moveToBottom(); return }
        }

        if vm.isSearching {
            handleSearchKey(keyCode: keyCode, chars: chars, modifiers: modifiers, vm: vm)
        } else {
            handleNormalKey(keyCode: keyCode, chars: chars, modifiers: modifiers, vm: vm)
        }
    }

    private func handleNormalKey(keyCode: UInt16, chars: String?, modifiers: NSEvent.ModifierFlags, vm: SessionListViewModel) {
        // Handle gg sequence: if g is pending and another g arrives, go to top
        if pendingG {
            pendingG = false
            if chars == "g" {
                vm.moveToTop()
                return
            }
            // Not a second g — fall through to normal handling
        }

        // Shift+Tab — move up
        if keyCode == 48 && modifiers.contains(.shift) {
            vm.moveSelectionUp()
            return
        }

        // Ctrl+key combos
        if modifiers.contains(.control), let chars {
            switch chars {
            case "d": vm.moveSelectionBy(8); return
            case "u": vm.moveSelectionBy(-8); return
            case "f": vm.moveSelectionBy(15); return
            case "b": vm.moveSelectionBy(-15); return
            default: break
            }
        }

        switch (keyCode, chars) {
        // ? — toggle help popover
        case (_, "?"):
            vm.showingHelp.toggle()
        // / to enter search
        case (_, "/"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                vm.enterSearch()
            }
        // c — toggle the closed-sessions view (Enter reopens the selected row)
        case (_, "c"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                vm.toggleRecentsMode()
            }
        // v — toggle list/tree view mode
        case (_, "v"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                vm.toggleViewMode()
            }
        // r — cycle source filter: all / local only / remote only
        case (_, "r"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                vm.cycleSourceFilter()
            }
        // f — request fork (Claude sessions only)
        case (_, "f"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                vm.requestFork()
            }
        // G (shift+g) — go to bottom
        case (_, "G"):
            vm.moveToBottom()
        // g — start gg sequence
        case (_, "g"):
            pendingG = true
        // j, Down arrow, or Tab
        case (_, "j"), (125, _), (48, _):
            vm.moveSelectionDown()
        // k or Up arrow
        case (_, "k"), (126, _):
            vm.moveSelectionUp()
        // l or Right arrow — jump to next group (tree mode only)
        case (_, "l"), (124, _):
            if vm.isTreeMode { vm.jumpToNextGroup() }
        // h or Left arrow — jump to previous group (tree mode only)
        case (_, "h"), (123, _):
            if vm.isTreeMode { vm.jumpToPreviousGroup() }
        // Home key — go to top
        case (115, _):
            vm.moveToTop()
        // End key — go to bottom
        case (119, _):
            vm.moveToBottom()
        // U (shift+u) — mark all as read
        case (_, "U"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                vm.requestMarkAllRead()
            }
        // u — mark as read (works for both local and remote rows)
        case (_, "u"):
            vm.markSelectedRowRead()
        // o — open detail view
        case (_, "o"):
            openDetailForSelected(vm: vm)
        // Enter, Return, or e
        case (36, _), (76, _), (_, "e"):
            executeSessionAction(vm: vm)
        // w — open the row's claude.ai session in the browser. On a remote row
        // this matches Enter; on a bridged local row it picks the web half of
        // the pair instead of the terminal Enter would focus. No-op on rows
        // with no cloud presence.
        case (_, "w"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                openSelectedOnWeb(vm: vm)
            }
        // t — suggest a title describing what the session is doing now
        case (_, "t"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                vm.requestTitleSuggestion()
            }
        // x — kill session process
        case (_, "x"):
            if vm.pendingKillSessionId == nil && !vm.pendingMarkAllRead && vm.pendingForkSessionId == nil {
                vm.requestKill()
            }
        // y — confirm kill, mark all read, fork, or a suggested title
        case (_, "y"):
            if vm.pendingKillSessionId != nil {
                vm.confirmKill()
            } else if vm.pendingMarkAllRead {
                vm.confirmMarkAllRead()
            } else if let forkId = vm.pendingForkSessionId,
                      let session = vm.sessions.first(where: { $0.id == forkId }) {
                _ = vm.confirmFork()
                SessionAction.execute(
                    target: .forkSession(session),
                    markRead: { vm.markSessionRead($0) },
                    rememberFocused: { vm.rememberFocusedSession($0) },
                    dismiss: { [weak self] in self?.dismissPanelAfterAction() },
                    remoteBrowserCoordinator: remoteBrowserCoordinator
                )
            } else if vm.pendingForkSessionId == nil {
                vm.acceptTitleSuggestion()
            }
        // n — cancel kill, mark all read, fork, or a suggested title
        case (_, "n"):
            if vm.pendingKillSessionId != nil {
                vm.cancelKill()
            } else if vm.pendingMarkAllRead {
                vm.cancelMarkAllRead()
            } else if vm.pendingForkSessionId != nil {
                vm.cancelFork()
            } else {
                vm.dismissTitleSuggestion()
            }
        // q or Escape — cancel kill/mark all read/fork or close panel
        case (_, "q"), (53, _):
            if vm.pendingKillSessionId != nil {
                vm.cancelKill()
            } else if vm.pendingMarkAllRead {
                vm.cancelMarkAllRead()
            } else if vm.pendingForkSessionId != nil {
                vm.cancelFork()
            } else if vm.dismissTitleSuggestion() {
                // Discarding the selected row's title suggestions takes the press.
            } else if !vm.backOutOfRecentsMode() {
                // Backing out of `c` takes one press, like cancelling a pending
                // confirmation, before the same key closes the panel.
                dismissPanel()
            }
        default:
            break
        }
    }

    // Returns true and stamps the throttle if enough time has passed since
    // the last accepted scroll, false if the event should be dropped.
    private func throttleDetailScroll() -> Bool {
        detailScrollThrottle.allow(now: ProcessInfo.processInfo.systemUptime)
    }

    private func handleDetailKey(keyCode: UInt16, chars: String?, modifiers: NSEvent.ModifierFlags, vm: SessionDetailViewModel) {
        // Handle search mode input
        if vm.isSearching {
            handleDetailSearchKey(keyCode: keyCode, chars: chars, modifiers: modifiers, vm: vm)
            return
        }

        // Standard macOS editing shortcuts for the selectable transcript text.
        // The floating panel swallows every keyDown before AppKit's responder
        // chain runs (there's no Edit menu), so Cmd+C / Cmd+A would otherwise
        // never reach the text element that owns the current selection. Forward
        // them to the first responder via the standard action selectors; if
        // nothing is selected the send is a harmless no-op.
        if modifiers.contains(.command), let chars {
            // A Cmd shortcut is never part of a `gg` sequence — cancel any
            // pending `g` so a later bare `g` doesn't spuriously jump to top
            // (mirrors the resets in `handleNormalKey`).
            pendingG = false
            switch chars {
            case "c":
                NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                return
            case "a":
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                return
            case "f":
                // Standard Find shortcut, mirroring the `/` binding below.
                vm.enterSearch()
                return
            default:
                break
            }
        }

        // Handle gg sequence
        if pendingG {
            pendingG = false
            if chars == "g" {
                if throttleDetailScroll() { vm.scrollCommand = .top }
                return
            }
        }

        // Ctrl+key combos (chars from charactersIgnoringModifiers is the base letter)
        if modifiers.contains(.control), let chars {
            switch chars {
            case "d":
                if throttleDetailScroll() { vm.scrollCommand = .halfPageDown }
                return
            case "u":
                if throttleDetailScroll() { vm.scrollCommand = .halfPageUp }
                return
            case "f":
                if throttleDetailScroll() { vm.scrollCommand = .pageDown }
                return
            case "b":
                if throttleDetailScroll() { vm.scrollCommand = .pageUp }
                return
            default:
                break
            }
        }

        switch (keyCode, chars) {
        // q or Escape — back to list
        case (_, "q"), (53, _):
            pendingG = false
            navigationState.backToList()
        // G — jump to bottom
        case (_, "G"):
            if throttleDetailScroll() { vm.scrollCommand = .bottom }
        // g — start gg sequence
        case (_, "g"):
            pendingG = true
        // j or Down arrow — line down
        case (_, "j"), (125, _):
            if throttleDetailScroll() { vm.scrollCommand = .lineDown }
        // k or Up arrow — line up
        case (_, "k"), (126, _):
            if throttleDetailScroll() { vm.scrollCommand = .lineUp }
        // / — enter search mode
        case (_, "/"):
            vm.enterSearch()
        // n — next search match
        case (_, "n"):
            vm.nextMatch()
        // N — previous search match
        case (_, "N"):
            vm.previousMatch()
        default:
            break
        }
    }

    private func handleDetailSearchKey(keyCode: UInt16, chars: String?, modifiers: NSEvent.ModifierFlags, vm: SessionDetailViewModel) {
        switch keyCode {
        // Escape — exit search
        case 53:
            vm.exitSearch()
        // Enter/Return — confirm search (exit typing mode but keep matches highlighted)
        case 36, 76:
            vm.isSearching = false
        // Delete/Backspace
        case 51:
            vm.deleteSearchCharacter()
        // Cmd+V — paste from clipboard
        case 9 where modifiers.contains(.command):
            if let paste = NSPasteboard.general.string(forType: .string) {
                let sanitized = paste.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: "")
                vm.appendSearchCharacter(sanitized)
            }
        // Ctrl+W — delete word backward
        case 13 where modifiers.contains(.control):
            vm.deleteSearchWord()
        // Ctrl+U — clear search query
        case 32 where modifiers.contains(.control):
            vm.clearSearchQuery()
        default:
            if let chars, !chars.isEmpty, !modifiers.contains(.control), !modifiers.contains(.command) {
                vm.appendSearchCharacter(chars)
            }
        }
    }

    private func handleSearchKey(keyCode: UInt16, chars: String?, modifiers: NSEvent.ModifierFlags, vm: SessionListViewModel) {
        switch keyCode {
        // Escape — exit search
        case 53:
            vm.exitSearch()
        // Tab — toggle navigation mode
        case 48:
            if modifiers.contains(.shift) {
                vm.isNavigatingSearch = false
            } else {
                vm.isNavigatingSearch = true
            }
        // Delete/Backspace
        case 51:
            if vm.isNavigatingSearch {
                vm.isNavigatingSearch = false
            } else {
                vm.deleteSearchCharacter()
            }
        // Enter/Return — focus selected session or handle recall result
        case 36, 76:
            executeSessionAction(vm: vm)
        // Down arrow
        case 125:
            vm.moveSelectionDown()
        // Up arrow
        case 126:
            vm.moveSelectionUp()
        // Cmd+V — paste from clipboard
        case 9 where modifiers.contains(.command):
            if let paste = NSPasteboard.general.string(forType: .string) {
                if vm.isNavigatingSearch { vm.isNavigatingSearch = false }
                let sanitized = paste.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: "")
                vm.appendSearchCharacter(sanitized)
            }
        // Ctrl+W — delete word backward
        case 13 where modifiers.contains(.control):
            if vm.isNavigatingSearch { vm.isNavigatingSearch = false }
            vm.deleteSearchWord()
        // Ctrl+U — clear search query
        case 32 where modifiers.contains(.control):
            if vm.isNavigatingSearch { vm.isNavigatingSearch = false }
            vm.clearSearchQuery()
        default:
            if vm.isNavigatingSearch {
                // j/k navigation while in nav mode
                if chars == "j" {
                    vm.moveSelectionDown()
                } else if chars == "k" {
                    vm.moveSelectionUp()
                } else if chars == "o" {
                    openDetailForSelected(vm: vm)
                }
            } else if let chars, !chars.isEmpty {
                vm.appendSearchCharacter(chars)
            }
        }
    }

    private func openDetailForSelected(vm: SessionListViewModel) {
        if let session = vm.selectedSession {
            pendingG = false
            vm.markSessionRead(session)
            navigationState.openDetail(for: session)
        } else if let result = vm.selectedRecallResult {
            pendingG = false
            navigationState.openDetail(for: result, session: vm.session(for: result))
        }
    }

    /// Open the selected row's claude.ai session in the browser, regardless of
    /// whether the row is a pure-remote row or the local half of a bridged
    /// pair. This is the "choose the web side" counterpart to Enter, which
    /// always prefers the local terminal when one exists.
    ///
    /// Mark-read goes through `markSelectedRowRead` (row-type-agnostic) so it
    /// covers both cases; the local twin is the visible row in the bridged
    /// case, and clearing its unread state is what the user sees.
    private func openSelectedOnWeb(vm: SessionListViewModel) {
        guard let url = vm.selectedWebUrl else { return }
        vm.markSelectedRowRead()
        vm.rememberSelectedRow()
        dispatch(.openRemote(url), vm: vm)
    }

    private func executeSessionAction(vm: SessionListViewModel) {
        let target: SessionActionTarget
        if case .remote(let remote) = vm.selectedRow {
            // Enter on a remote row opens its claude.ai URL and stamps a local
            // read receipt. Mark-read goes through `markSelectedRowRead` (not
            // the `SessionAction.execute` `markRead` closure, which is
            // local-session-typed) so the unread pill clears immediately.
            // FIXME: `SessionAction.execute` still has no row-type-agnostic
            // mark-read closure, so remote rows must be marked read here
            // rather than by `dispatch`.
            vm.markSelectedRowRead()
            // `.openRemote` never calls the local-typed `rememberFocused`
            // closure, so remember the row here for a quick reopen.
            vm.rememberSelectedRow()
            target = .openRemote(remote.webUrl)
        } else if let session = vm.selectedSession {
            target = session.isActive ? .activeSession(session) : .inactiveSession(session)
        } else if let result = vm.selectedRecallResult {
            // A deleted transcript can't be resumed (`claude --resume` fails
            // with "No conversation found"). Open the detail view instead,
            // which explains why and shows the message the index kept.
            if vm.isTranscriptDeleted(result) {
                openDetailForSelected(vm: vm)
                return
            }
            target = .recallResult(result, matchedSession: vm.session(for: result))
        } else {
            return
        }

        dispatch(target, vm: vm)
    }

    /// Shared tail for every `SessionAction.execute` call site. Callers own any
    /// site-specific work (e.g. row-type-agnostic mark-read) before dispatching.
    private func dispatch(_ target: SessionActionTarget, vm: SessionListViewModel) {
        SessionAction.execute(
            target: target,
            markRead: { vm.markSessionRead($0) },
            rememberFocused: { vm.rememberFocusedSession($0) },
            dismiss: { [weak self] in self?.dismissPanelAfterAction() },
            remoteBrowserCoordinator: remoteBrowserCoordinator
        )
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Activation → panel

    /// Dock icon and Cmd+Tab entry only while the panel is pinned. A pinned
    /// panel is an ordinary window you want to switch back to; the transient
    /// panel already has the hotkey and the menu bar, and everyone who never
    /// pins it keeps a pure menu-bar app. Pure + static for testing.
    nonisolated static func activationPolicy(keepOpen: Bool) -> NSApplication.ActivationPolicy {
        keepOpen ? .regular : .accessory
    }

    /// In `.regular` mode Seshctl is a Dock / Cmd+Tab citizen, but it owns no
    /// ordinary window: the session list lives in a non-activating
    /// `FloatingPanel`. Without this hook, switching to Seshctl would activate
    /// an app that displays nothing at all. Activation *is* the request to show
    /// the panel. In `.accessory` mode activation only comes from our own
    /// windows and alerts, so this does nothing.
    ///
    /// Cases that activate the app for their own reasons and must not drag the
    /// panel up with them:
    /// - **Launch.** The app activates when opened, including at login. Popping
    ///   the panel over whatever the user is doing at boot is hostile, so
    ///   activations within `launchActivationGrace` of launch are ignored.
    /// - **Modal alerts.** The install and uninstall flows each call
    ///   `NSApp.activate` before `runModal`; the panel sits at `.floating`
    ///   level and would cover the alert it was raised for.
    /// - **Any other window of ours** — Editor Integrations, Sparkle's update
    ///   prompt — which activates the app when shown.
    func applicationDidBecomeActive(_ notification: Notification) {
        let respond = Self.shouldShowPanelOnActivation(
            isRegular: NSApp.activationPolicy() == .regular,
            sinceLaunch: Date().timeIntervalSince(launchedAt),
            hasModal: NSApp.modalWindow != nil,
            hasOtherWindow: hasOtherVisibleWindow()
        )
        if respond { showOrFocusPanel() }
    }

    /// Clicking the Dock icon. `hasVisibleWindows` is unreliable here (a pinned
    /// panel is visible but non-activating), so decide from the panel itself.
    /// An explicit Dock click wins over our other windows and the launch grace.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let respond = Self.shouldShowPanelOnActivation(
            isRegular: NSApp.activationPolicy() == .regular,
            sinceLaunch: .infinity,
            hasModal: NSApp.modalWindow != nil,
            hasOtherWindow: false
        )
        if respond { showOrFocusPanel() }
        return true
    }

    /// Whether an app activation should show or focus the panel. Pure + static
    /// for testing; see `applicationDidBecomeActive` for why each case opts out.
    nonisolated static func shouldShowPanelOnActivation(
        isRegular: Bool, sinceLaunch: TimeInterval, hasModal: Bool, hasOtherWindow: Bool
    ) -> Bool {
        isRegular && sinceLaunch >= launchActivationGrace && !hasModal && !hasOtherWindow
    }

    /// Activation means "take me to Seshctl": show a hidden panel, or give
    /// keyboard focus to a pinned one that's visible but unfocused.
    private func showOrFocusPanel() {
        guard let panel else { return }
        if panel.isVisible {
            if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
        } else {
            showPanel()
        }
    }

    /// A visible window other than the panel that could take focus — Editor
    /// Integrations, Sparkle's update prompt. Status-bar windows can't become
    /// main, so they don't count.
    private func hasOtherVisibleWindow() -> Bool {
        NSApp.windows.contains { $0 !== panel && $0.isVisible && $0.canBecomeMain }
    }

    // MARK: - First-launch installer

    /// Append a timestamped line to `~/Library/Logs/Seshctl/install.log`.
    /// Used for the silent-refresh path so we have an audit trail of when the
    /// hooks/symlinks were re-applied (and when they failed) without
    /// surfacing a UI dialog. Failures are intentionally silent — if we can't
    /// write the log, the rest of the launch must still proceed.
    private func appendInstallLog(_ message: String) {
        let logDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Seshctl")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("install.log")
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: logFile) {
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: logFile)
        }
    }

    /// Fire-and-forget background scan for stale editor-extension installs.
    /// Mirrors the silent-refresh model used for hooks: only editors that have
    /// the seshctl extension at a different version than what we ship get
    /// reinstalled. Editors that opted out (no extension installed) are left
    /// alone. All results — success and failure — go to install.log via the
    /// existing `appendInstallLog` helper.
    private func refreshEditorExtensionsInBackground() {
        let bundleURL = Bundle.main.bundleURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let installer = ExtensionInstaller(appLocator: NSWorkspaceAppLocator())
            // A missing .vsix.version sidecar makes the refresh a no-op (we
            // can't decide if anything is outdated). Surface it so botched
            // release artifacts show up in install.log instead of being
            // silently dropped.
            let sidecarMissing = (installer.bundledVersion(bundleURL: bundleURL) == nil)
            let lines = installer.refreshExistingInstalls(bundleURL: bundleURL)
            guard sidecarMissing || !lines.isEmpty else { return }
            DispatchQueue.main.async {
                if sidecarMissing {
                    self?.appendInstallLog("WARN: bundled .vsix.version sidecar missing at \(bundleURL.path)/Contents/Resources/extensions/seshctl.vsix.version — extension refresh skipped")
                }
                for line in lines {
                    self?.appendInstallLog(line)
                }
            }
        }
    }

    /// Reconcile install state against the running bundle on every launch.
    /// The pure decision lives in
    /// `FirstLaunchInstaller.reconcileInstall(...)`; this method only
    /// dispatches the side effects for each case:
    ///
    ///   - `.notRunningFromBundle` / `.noChange`: no-op, return `false`.
    ///   - `.needsFreshInstall`: show the welcome panel and (if the user
    ///     clicks Install) run the installer. Returns `true` iff the install
    ///     succeeded on this launch — callers use that to suppress the panel
    ///     auto-show so the system Accessibility prompt has the foreground.
    ///   - `.needsRefresh(reason)`: silently re-run `install(bundleURL:)` to
    ///     refresh hooks / symlinks / marker, logging both success and
    ///     failure to `~/Library/Logs/Seshctl/install.log`. Returns `false`.
    @discardableResult
    private func runFirstLaunchInstallerIfNeeded() -> Bool {
        let bundleURL = Bundle.main.bundleURL
        let currentVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
        let decision = FirstLaunchInstaller.reconcileInstall(
            bundleURL: bundleURL, currentVersion: currentVersion
        )

        switch decision {
        case .notRunningFromBundle, .noChange:
            return false
        case .needsFreshInstall:
            return showWelcomePanelAndInstall(bundleURL: bundleURL)
        case .needsRefresh(let reason):
            do {
                _ = try FirstLaunchInstaller.install(bundleURL: bundleURL)
                appendInstallLog("silent refresh applied for bundle \(bundleURL.path) (reason: \(reason))")
            } catch {
                appendInstallLog("silent refresh failed: \(error.localizedDescription) — bundle: \(bundleURL.path)")
            }
            return false
        }
    }

    /// Present the first-launch welcome panel. Returns `true` iff the user
    /// clicked Install AND `FirstLaunchInstaller.install` succeeded. On
    /// "Quit" we terminate the app; on install failure we surface a warning
    /// alert and return `false` (the user can retry from a terminal).
    private func showWelcomePanelAndInstall(bundleURL: URL) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Set up seshctl on this Mac?"
        alert.informativeText = """
            seshctl needs to wire itself into Claude Code and Codex. Clicking Install will:

            • Symlink ~/.local/bin/seshctl → app's bundled CLI
            • Drop ~/.local/bin/seshctl-uninstall (cleanup script)
            • Register Claude Code hooks in ~/.claude/settings.json
            • Register Codex hooks in ~/.agents/hooks.json

            After install, macOS will ask you for Accessibility permission, and (later, the first time you focus a session) Automation permission for each browser/terminal — these let seshctl raise the right window. All operations are idempotent and reversible via the 'Uninstall Seshctl…' item in seshctl's menu bar icon.
            """
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: "Quit")

        // Ensure the alert comes to front even when Seshctl is not the active app.
        NSApp.activate(ignoringOtherApps: true)

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            do {
                _ = try FirstLaunchInstaller.install(bundleURL: bundleURL)
                return true
            } catch {
                let errorAlert = NSAlert()
                errorAlert.messageText = "seshctl install failed"
                errorAlert.informativeText = """
                    \(error.localizedDescription)

                    You can retry from a terminal with `seshctl install`.
                    """
                errorAlert.alertStyle = .warning
                errorAlert.addButton(withTitle: "Continue")
                errorAlert.runModal()
                return false
            }
        case .alertSecondButtonReturn:
            NSApp.terminate(nil)
            return false
        default:
            return false
        }
    }

    // MARK: - Status item

    /// Menu bar glyph: the same three-row session stack as the app icon, front
    /// row solid with the status dot punched through it.
    ///
    /// Drawn in code rather than shipped as an asset — the bundle is assembled
    /// by `scripts/build-app-bundle.sh`, not Xcode, so there's no asset catalog
    /// to hold a multi-scale image, and drawing stays crisp on any display
    /// scale factor.
    ///
    /// Template images keep only their alpha channel — macOS discards the color
    /// and re-tints for light/dark menu bars. That constrains the design twice:
    /// the two back rows recede via reduced alpha rather than a lighter color,
    /// and the status dot is punched out with an even-odd winding rule rather
    /// than painted in a background color, which would render as opaque black.
    ///
    /// Replaces `rectangle.stack.fill`, whose rounded stacked rectangles read
    /// as a suitcase at menu bar size.
    static func statusBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            // Back rows — narrower and dimmer the further back they sit.
            for (rect, alpha) in [
                (NSRect(x: 5, y: 12.0, width: 9, height: 3.4), 0.38),
                (NSRect(x: 3, y: 7.0, width: 12, height: 3.4), 0.62),
            ] {
                NSColor.black.withAlphaComponent(alpha).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 1.7, yRadius: 1.7).fill()
            }

            // Front (live) row, solid, with the dot knocked out of it.
            let front = NSBezierPath(
                roundedRect: NSRect(x: 1, y: 1.1, width: 16, height: 4.2),
                xRadius: 2.1,
                yRadius: 2.1
            )
            front.append(NSBezierPath(ovalIn: NSRect(x: 3.9, y: 2.05, width: 2.3, height: 2.3)))
            front.windingRule = .evenOdd
            NSColor.black.setFill()
            front.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Seshctl"
        return image
    }

    private func setupStatusItem() {
        // Respect the user's "Show menu bar icon" preference. Default `true`
        // when the key is unset so first-launch installs and existing users
        // (who have never written the key) see the icon.
        let prefs = UserDefaults.standard
        let shouldShow: Bool = {
            if prefs.object(forKey: AppearanceDefaults.showStatusBarIconKey) == nil {
                return AppearanceDefaults.showStatusBarIconDefault
            }
            return prefs.bool(forKey: AppearanceDefaults.showStatusBarIconKey)
        }()
        guard shouldShow else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        item.button?.image = Self.statusBarIcon()

        let menu = NSMenu()
        menu.delegate = self

        // 1. Show / Hide Seshctl (title updated dynamically in menuWillOpen).
        // The Cmd+Shift+S key equivalent here is purely for display — the
        // real global hotkey is registered via KeyboardShortcuts above.
        let toggle = NSMenuItem(
            title: "Show Seshctl",
            action: #selector(statusItemTogglePanel),
            keyEquivalent: "s"
        )
        toggle.keyEquivalentModifierMask = [.command, .shift]
        toggle.target = self
        menu.addItem(toggle)
        toggleItem = toggle

        // 2. Separator.
        menu.addItem(NSMenuItem.separator())

        // 3. Hide menu bar icon — flips the preference to false so this
        // status item disappears. Recovery is via the triple-dot settings
        // menu's "Show menu bar icon" toggle.
        let hideIcon = NSMenuItem(
            title: "Hide menu bar icon",
            action: #selector(statusItemHideIcon),
            keyEquivalent: ""
        )
        hideIcon.target = self
        menu.addItem(hideIcon)

        // 4. Separator.
        menu.addItem(NSMenuItem.separator())

        // 5. Uninstall Seshctl…
        let uninstall = NSMenuItem(
            title: "Uninstall Seshctl…",
            action: #selector(statusItemUninstall),
            keyEquivalent: ""
        )
        uninstall.target = self
        menu.addItem(uninstall)

        // 6. Quit Seshctl with the canonical Cmd+Q shortcut.
        let quit = NSMenuItem(
            title: "Quit Seshctl",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quit.keyEquivalentModifierMask = [.command]
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    @objc private func statusItemTogglePanel() {
        togglePanel()
    }

    @objc private func statusItemUninstall() {
        runUninstallFlow()
    }

    @objc private func statusItemHideIcon() {
        UserDefaults.standard.set(false, forKey: AppearanceDefaults.showStatusBarIconKey)
        // The defaults observer below also reconciles, but tear down here for
        // immediate feedback in case the observer skips due to setting the
        // value while observing.
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
        }
        statusItem = nil
        toggleItem = nil
    }

    // MARK: - Status item preference observer

    /// Observe `UserDefaults.didChangeNotification` so the "Show menu bar
    /// icon" toggle in SettingsPopover takes effect immediately. The
    /// notification fires for *every* defaults change (e.g. the repo accent
    /// bar toggle too), so the handler runs an idempotent reconcile.
    private func observeStatusItemPreference() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            // The queue is `.main`, so we're already on the main thread —
            // hop to the MainActor for Swift 6 concurrency checking.
            Task { @MainActor [weak self] in
                self?.reconcileStatusItemVisibility()
                self?.reconcileKeepOpenMode()
            }
        }
    }

    /// Push the "Keep panel open" and "Always in front" preferences into the
    /// panel and the activation policy. Idempotent — it rides the same
    /// catch-all defaults notification as the status item, which fires for
    /// every preference change. `atLaunch` suppresses the show-on-enable, so
    /// the launch path alone decides whether the panel appears (it stays
    /// hidden after a fresh install, for the Accessibility prompt).
    private func reconcileKeepOpenMode(atLaunch: Bool = false) {
        let prefs = UserDefaults.standard
        func flag(_ key: String, default fallback: Bool) -> Bool {
            prefs.object(forKey: key) == nil ? fallback : prefs.bool(forKey: key)
        }
        let keepOpen = flag(AppearanceDefaults.keepPanelOpenKey,
                            default: AppearanceDefaults.keepPanelOpenDefault)
        let alwaysInFront = flag(AppearanceDefaults.panelAlwaysInFrontKey,
                                 default: AppearanceDefaults.panelAlwaysInFrontDefault)
        // Panel mode before activation policy: dropping to `.accessory` can
        // take key focus from the panel, and a panel still flagged keep-open at
        // that moment would stay up, unfocused and floating, instead of
        // dismissing like a transient panel.
        if let panel, panel.keepOpen != keepOpen || panel.alwaysInFront != alwaysInFront {
            panel.setWindowMode(keepOpen: keepOpen, alwaysInFront: alwaysInFront)
            // Turning the mode on while the panel is hidden is a request to see
            // it: the setting is only reachable from the panel's own settings
            // popover, so the user is looking at it right now.
            if keepOpen, !panel.isVisible, !atLaunch {
                showPanel()
            }
        }
        let policy = Self.activationPolicy(keepOpen: keepOpen)
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }

    private func reconcileStatusItemVisibility() {
        let prefs = UserDefaults.standard
        let shouldShow: Bool = {
            if prefs.object(forKey: AppearanceDefaults.showStatusBarIconKey) == nil {
                return AppearanceDefaults.showStatusBarIconDefault
            }
            return prefs.bool(forKey: AppearanceDefaults.showStatusBarIconKey)
        }()
        if shouldShow && statusItem == nil {
            setupStatusItem()
        } else if !shouldShow, let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            toggleItem = nil
        }
    }

    // Note: no `deinit` to remove `defaultsObserver`. AppDelegate's lifetime
    // is process-scope, and accessing the non-Sendable observer token from a
    // nonisolated deinit would require unsafe concurrency annotations under
    // Swift 6.

    /// Trigger an immediate Sparkle update check. Used by the SettingsPopover
    /// "Check for Updates…" button. The standard updater controller surfaces
    /// its own UI — either the update prompt with release notes (if a newer
    /// version is in the appcast) or its "you're up to date" sheet.
    private func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    /// Shared uninstall flow used by both the status bar menu's "Uninstall
    /// Seshctl…" item and the in-app SettingsPopover's "Uninstall…" button.
    /// Presents the confirm dialog (with a session-history checkbox), calls
    /// `FirstLaunchInstaller.uninstall(...)`, surfaces success/error dialogs,
    /// and terminates the app on success.
    private func runUninstallFlow() {
        // Confirm. Terse body — the checkbox explains what the optional
        // extra deletion does, so the body stays focused on what always
        // happens.
        let confirm = NSAlert()
        confirm.messageText = "Uninstall Seshctl?"
        confirm.informativeText = """
            This removes the CLI symlinks, hook registrations, and \
            ~/.local/share/seshctl/hooks/. Seshctl.app itself is preserved — \
            drag the app to Trash to complete.
            """
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: "Cancel")
        let uninstallButton = confirm.addButton(withTitle: "Uninstall")
        // Cancel is the default (first button). Mark the destructive button.
        uninstallButton.hasDestructiveAction = true

        // Inline checkbox keeps the dialog single-window and native-feeling.
        let checkbox = NSButton(
            checkboxWithTitle: "Also delete session history (~/.local/share/seshctl/seshctl.db)",
            target: nil,
            action: nil
        )
        checkbox.state = .off
        confirm.accessoryView = checkbox

        // Ensure the alert comes to front even when Seshctl is not the active app.
        NSApp.activate(ignoringOtherApps: true)

        let response = confirm.runModal()
        guard response == .alertSecondButtonReturn else { return }

        let deleteHistory = (checkbox.state == .on)

        // Best-effort: tell each editor that has our extension to uninstall it
        // before we tear down our own install state. Failures here are logged
        // but never block the main uninstall — partial cleanup is still better
        // than no cleanup, and the user can always re-run `code --uninstall-extension`
        // by hand.
        let extensionInstaller = ExtensionInstaller(appLocator: NSWorkspaceAppLocator())
        let extensionLogs = extensionInstaller.uninstallAllEditorExtensions()
        for line in extensionLogs {
            appendInstallLog(line)
        }

        // Run the installer. On failure, surface the error and bail without
        // terminating so the user can fall back to `seshctl uninstall`.
        do {
            _ = try FirstLaunchInstaller.uninstall(deleteSessionHistory: deleteHistory)
        } catch {
            let errorAlert = NSAlert()
            errorAlert.messageText = "Uninstall failed"
            errorAlert.informativeText = """
                \(error.localizedDescription)

                You can retry from a terminal with `seshctl uninstall`.
                """
            errorAlert.alertStyle = .warning
            errorAlert.addButton(withTitle: "Continue")
            errorAlert.runModal()
            return
        }

        // Success — offer to reveal the .app in Finder, then terminate.
        // Mention TCC residue since Automation/Accessibility grants persist
        // by design and the user has to revoke them manually.
        let done = NSAlert()
        done.messageText = "Seshctl uninstalled."
        done.informativeText = """
            Drag Seshctl.app from /Applications to Trash to complete.

            macOS Automation and Accessibility grants persist by design — to \
            revoke them, open System Settings → Privacy & Security.
            """
        done.addButton(withTitle: "Show in Finder")
        done.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        let doneResponse = done.runModal()
        if doneResponse == .alertFirstButtonReturn {
            let appURL = URL(fileURLWithPath: "/Applications/Seshctl.app")
            NSWorkspace.shared.activateFileViewerSelecting([appURL])
        }
        NSApp.terminate(nil)
    }
}

// MARK: - NSMenuDelegate

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        // Keep the toggle item's title in sync with the current panel state.
        // The panel hides itself on click-outside (FloatingPanel.resignKey)
        // so its visibility is the right source of truth here.
        toggleItem?.title = toggleWouldHide ? "Hide Seshctl" : "Show Seshctl"
    }
}

// MARK: - Root View

struct RootView: View {
    @ObservedObject var navigationState: NavigationState
    @ObservedObject var listViewModel: SessionListViewModel
    @ObservedObject var connectionStore: ClaudeCodeConnectionStore
    var onOpenSelected: (() -> Void)?
    var onOpenDetail: ((Session) -> Void)?
    /// Supplied by `AppDelegate` so a bridged row's cloud glyph can open the
    /// claude.ai half of the pair with the mouse. Same effect as the `w` key.
    var onOpenWeb: ((Session) -> Void)?
    var onOpenRecallDetail: ((RecallResult, Session?) -> Void)?
    /// Supplied by `AppDelegate` for the in-app SettingsPopover's Application
    /// section. Threaded through `RootView` so the AppDelegate can stay the
    /// single owner of the uninstall + terminate side effects.
    var onUninstall: (() -> Void)?
    /// Supplied by `AppDelegate` so the in-app SettingsPopover's Editor
    /// Integrations section can open the same window the post-install flow
    /// shows. Threaded through `RootView` and `SessionListView` to reach
    /// `SettingsPopover`.
    var onOpenIntegrations: (() -> Void)?
    /// Supplied by `AppDelegate` to drive Sparkle's `checkForUpdates(_:)` from
    /// the SettingsPopover's About section. Threaded through `RootView` and
    /// `SessionListView` for the same reason as `onOpenIntegrations`.
    var onCheckForUpdates: (() -> Void)?
    var onQuit: (() -> Void)?

    var body: some View {
        Group {
            switch navigationState.screen {
            case .list:
                SessionListView(
                    viewModel: listViewModel,
                    connectionStore: connectionStore,
                    onOpenSelected: onOpenSelected,
                    onOpenDetail: onOpenDetail,
                    onOpenWeb: onOpenWeb,
                    onOpenRecallDetail: onOpenRecallDetail,
                    onUninstall: onUninstall,
                    onOpenIntegrations: onOpenIntegrations,
                    onCheckForUpdates: onCheckForUpdates,
                    onQuit: onQuit
                )
            case .detail:
                if let detailVM = navigationState.detailViewModel {
                    SessionDetailView(viewModel: detailVM)
                }
            }
        }
    }
}
