import AppKit
import Foundation
import Testing

@testable import SeshctlCore
@testable import SeshctlRecall
@testable import SeshctlUI

// Serialized: the clipboard tests share `NSPasteboard.general`.
@Suite("OpenCode integration", .serialized)
struct OpenCodeIntegrationTests {
    private static let sessionId = "ses_dc119604dffeWZUDZGXqBGX5xb"
    private static let deepLink = URL(string: "opencode://session/\(sessionId)")!
    private static let terminal = "com.apple.Terminal"

    private static func session(conversationId: String? = sessionId, directory: String = NSTemporaryDirectory(), status: SessionStatus = .idle) -> Session {
        Session(
            id: UUID().uuidString, conversationId: conversationId, tool: .openCode, directory: directory,
            launchDirectory: nil, hostWorkspaceFolder: nil, lastAsk: nil, lastReply: nil, status: status,
            pid: nil, hostAppBundleId: OpenCode.bundleId, hostAppName: OpenCode.appName, windowId: nil,
            transcriptPath: nil, gitRepoName: nil, gitBranch: nil, launchArgs: nil,
            startedAt: Date(), updatedAt: Date(), lastReadAt: nil)
    }

    private static func recall(sessionId: String = sessionId, project: String = NSTemporaryDirectory()) -> RecallResult {
        RecallResult(agent: "opencode", role: "user", sessionId: sessionId, project: project,
                     timestamp: 0, score: 1, resumeCmd: "opencode -s \(sessionId)", text: "hi")
    }

    /// Terminal.app frontmost; the desktop app installed only when asked.
    private static func environment(appInstalled: Bool) -> MockSystemEnvironment {
        let env = MockSystemEnvironment()
        env.frontmostApp = terminal
        env.runningApps = [terminal]
        if appInstalled {
            env.appBundleURLs[OpenCode.bundleId] = URL(fileURLWithPath: "/Applications/OpenCode.app")
        }
        return env
    }

    private func run(_ target: SessionActionTarget, env: MockSystemEnvironment) -> (marked: [String], remembered: [String], dismissed: Int) {
        var marked: [String] = []
        var remembered: [String] = []
        var dismissed = 0
        SessionAction.execute(
            target: target, markRead: { marked.append($0.id) }, rememberFocused: { remembered.append($0.id) },
            dismiss: { dismissed += 1 }, environment: env, remoteBrowserCoordinator: nil)
        return (marked, remembered, dismissed)
    }

    /// The terminal resume script runs 0.3s after dispatch, off the main thread.
    private func resumeScripts(_ env: MockSystemEnvironment) async throws -> [String] {
        for _ in 0..<40 where env.executedScripts.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return env.executedScripts
    }

    // MARK: - Desktop app installed

    @Test("Enter opens the session's deep link for live, closed and History rows")
    @MainActor
    func appInstalledOpensDeepLink() {
        let session = Self.session()
        let targets: [SessionActionTarget] = [
            .activeSession(session), .inactiveSession(Self.session(status: .completed)),
            .recallResult(Self.recall(), matchedSession: nil), .recallResult(Self.recall(), matchedSession: session),
        ]
        for target in targets {
            let env = Self.environment(appInstalled: true)
            let result = run(target, env: env)
            #expect(env.openedURLs == [Self.deepLink])
            #expect(result.dismissed == 1)
            // The app does the rest: no terminal is opened or scripted.
            #expect(env.shellCommands.isEmpty)
            #expect(env.executedScripts.isEmpty)
        }
    }

    @Test("rows are marked read and remembered; a bare History result has no row to mark")
    @MainActor
    func marksAndRemembers() {
        let session = Self.session()
        let env = Self.environment(appInstalled: true)
        var result = run(.activeSession(session), env: env)
        #expect(result.marked == [session.id])
        #expect(result.remembered == [session.id])
        result = run(.recallResult(Self.recall(), matchedSession: session), env: env)
        #expect(result.marked == [session.id])
        result = run(.recallResult(Self.recall(), matchedSession: nil), env: env)
        #expect(result.marked.isEmpty)
        #expect(result.remembered.isEmpty)
    }

    @Test("the deep link doesn't need the session's folder to exist")
    @MainActor
    func deepLinkIgnoresMissingFolder() {
        let env = Self.environment(appInstalled: true)
        _ = run(.inactiveSession(Self.session(directory: "/nonexistent-\(UUID().uuidString)", status: .completed)), env: env)
        #expect(env.openedURLs == [Self.deepLink])
    }

    @Test("an unsafe id reaches neither a URL nor a shell command")
    @MainActor
    func unsafeIdGoesNowhere() {
        NSPasteboard.general.clearContents()
        for bad in ["ses_a; rm -rf ~", "../x", "ses_a/../../b", "foo"] {
            // Installed: the app is raised, nothing is navigated.
            var env = Self.environment(appInstalled: true)
            var result = run(.activeSession(Self.session(conversationId: bad)), env: env)
            #expect(env.openedURLs.isEmpty)
            #expect(env.shellCommands.map(\.1) == [["-b", OpenCode.bundleId]])
            #expect(result.dismissed == 1)

            // Not installed: nothing is typed into a terminal or copied.
            env = Self.environment(appInstalled: false)
            result = run(.recallResult(Self.recall(sessionId: bad), matchedSession: nil), env: env)
            #expect(env.openedURLs.isEmpty)
            #expect(env.shellCommands.isEmpty)
            #expect(env.executedScripts.isEmpty)
            #expect(result.dismissed == 1)
        }
        _ = run(.activeSession(Self.session(conversationId: nil)), env: Self.environment(appInstalled: false))
        #expect(NSPasteboard.general.string(forType: .string) == nil)
    }

    // MARK: - Terminal fallback

    @Test("without the app, Enter runs opencode -s in a new tab of the frontmost terminal")
    @MainActor
    func terminalFallback() async throws {
        let env = Self.environment(appInstalled: false)
        // The row's host app is the desktop app, which must not be used as
        // the terminal.
        let result = run(.activeSession(Self.session()), env: env)
        #expect(env.openedURLs.isEmpty)
        #expect(result.dismissed == 1)
        #expect(env.shellCommands.map(\.1) == [["-b", Self.terminal]])
        let scripts = try await resumeScripts(env)
        #expect(scripts.count == 1)
        #expect(scripts.first?.contains("opencode -s \(Self.sessionId)") == true)
        #expect(scripts.first?.contains("tell application \"Terminal\"") == true)
    }

    @Test("a History result takes the same terminal fallback")
    @MainActor
    func terminalFallbackForHistory() async throws {
        let env = Self.environment(appInstalled: false)
        _ = run(.recallResult(Self.recall(), matchedSession: nil), env: env)
        let scripts = try await resumeScripts(env)
        #expect(scripts.first?.contains("opencode -s \(Self.sessionId)") == true)
    }

    @Test("no terminal to type into: the command is copied")
    @MainActor
    func clipboardFallback() {
        NSPasteboard.general.clearContents()
        let env = Self.environment(appInstalled: false)
        env.frontmostApp = nil
        env.runningApps = []
        let result = run(.inactiveSession(Self.session(directory: "/tmp", status: .completed)), env: env)
        #expect(result.dismissed == 1)
        #expect(env.executedScripts.isEmpty)
        #expect(NSPasteboard.general.string(forType: .string) == "cd '/tmp' && opencode -s \(Self.sessionId)")
    }

    @Test("a deleted folder, or a row with no folder, copies the command")
    @MainActor
    func clipboardWhenFolderIsGone() {
        NSPasteboard.general.clearContents()
        var env = Self.environment(appInstalled: false)
        _ = run(.activeSession(Self.session(directory: "/nonexistent/opencode-test")), env: env)
        #expect(env.shellCommands.isEmpty)
        #expect(NSPasteboard.general.string(forType: .string) == "cd '/nonexistent/opencode-test' && opencode -s \(Self.sessionId)")

        // A row without a folder carries the app's name; no `cd` into that.
        env = Self.environment(appInstalled: false)
        _ = run(.activeSession(Self.session(directory: OpenCode.appName)), env: env)
        #expect(NSPasteboard.general.string(forType: .string) == "opencode -s \(Self.sessionId)")
    }

    @Test("fork has no command for OpenCode and just dismisses")
    @MainActor
    func forkDismisses() {
        let env = Self.environment(appInstalled: true)
        let result = run(.forkSession(Self.session()), env: env)
        #expect(result.dismissed == 1)
        #expect(env.openedURLs.isEmpty)
        #expect(env.executedScripts.isEmpty)
    }

    // MARK: - Resume command

    @Test("buildResumeCommand: opencode -s <id>, launch args ignored, unsafe ids refused")
    func buildResumeCommand() {
        var session = Self.session()
        session.launchArgs = "--model foo"
        #expect(TerminalController.buildResumeCommand(session: session) == "opencode -s \(Self.sessionId)")
        #expect(TerminalController.buildResumeCommand(session: Self.session(conversationId: "ses_a; rm -rf ~")) == nil)
        #expect(TerminalController.buildResumeCommand(session: Self.session(conversationId: nil)) == nil)
        #expect(TerminalController.buildForkCommand(session: session) == nil)
    }

    // MARK: - View model

    @Test("refresh mirrors sessions into rows with title and model")
    @MainActor
    func refreshMirrorsSessions() throws {
        let fixture = try OpenCodeFixture()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try fixture.addSession(id: "ses_live", directory: "/repo", title: "Greeting",
                               model: #"{"id":"claude-sonnet-4-5","providerID":"anthropic"}"#,
                               updated: now - 30_000, busy: now - 40_000, idle: now - 30_000,
                               messages: OpenCodeFixture.exchange(ask: "hello", reply: "Hi!", at: now - 30_000))
        try fixture.addSession(id: "ses_working", title: nil, updated: now - 5_000, busy: now - 5_000)
        try fixture.addSession(id: "ses_child", parent: "ses_live", updated: now - 1_000)
        let db = try SeshctlDatabase.temporary()
        let vm = SessionListViewModel(database: db, enableGC: false,
                                      openCodeReader: OpenCodeSessionReader(databaseURL: fixture.databaseURL))
        vm.refresh()

        #expect(Set(vm.sessions.compactMap(\.conversationId)) == ["ses_live", "ses_working"])
        let live = try #require(vm.sessions.first { $0.conversationId == "ses_live" })
        #expect(live.tool == .openCode)
        #expect(live.status == .idle)
        #expect(live.directory == "/repo")
        #expect(live.lastAsk == "hello")
        #expect(live.lastReply == "Hi!")
        #expect(live.hostAppBundleId == OpenCode.bundleId)
        #expect(vm.titlesById[live.id] == "Greeting")
        // Model ids are shown as OpenCode stores them.
        #expect(vm.modelsById[live.id] == "claude-sonnet-4-5")
        #expect(vm.activeRows.contains { $0.id == live.id })

        let working = try #require(vm.sessions.first { $0.conversationId == "ses_working" })
        #expect(working.status == .working)
        #expect(vm.titlesById[working.id] == nil)
        #expect(vm.modelsById[working.id] == "gpt-oss:20b")
    }

    @Test("OpenCode rewriting an untouched session's row doesn't make it unread or move it")
    @MainActor
    func sessionRowRewriteStaysRead() throws {
        let fixture = try OpenCodeFixture()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try fixture.addSession(id: "ses_quiet", created: now - 3 * 60 * 60_000, updated: now - 2 * 60 * 60_000,
                               busy: now - 2 * 60 * 60_000 - 5_000, idle: now - 2 * 60 * 60_000,
                               messages: OpenCodeFixture.exchange(ask: "q", reply: "r", at: now - 2 * 60 * 60_000))
        let db = try SeshctlDatabase.temporary()
        let vm = SessionListViewModel(database: db, enableGC: false,
                                      openCodeReader: OpenCodeSessionReader(databaseURL: fixture.databaseURL))
        vm.refresh()
        let row = try #require(vm.sessions.first)
        vm.markSessionRead(row)
        vm.refresh()
        #expect(!vm.unreadSessionIds.contains(row.id))

        // Later than the read, the app writes the session row and nothing else.
        try fixture.rename(sessionId: "ses_quiet", title: "Session", at: Int64(Date().timeIntervalSince1970 * 1000) + 1_000)
        let after = SessionListViewModel(database: db, enableGC: false,
                                         openCodeReader: OpenCodeSessionReader(databaseURL: fixture.databaseURL))
        after.refresh()
        let stored = try #require(try db.listSessions(limit: 10).first)
        #expect(stored.updatedAt == row.updatedAt)
        #expect(!after.unreadSessionIds.contains(row.id))
    }

    @Test("both polled tools sync side by side")
    @MainActor
    func bothToolsSync() throws {
        let openCode = try OpenCodeFixture()
        let openWebUI = try OpenWebUIFixture()
        let now = Date().timeIntervalSince1970
        try openCode.addSession(id: "ses_a", title: "From OpenCode", updated: Int64(now * 1000) - 30_000)
        try openWebUI.addChat(id: "chat-a", title: "From Open WebUI", updated: Int64(now) - 30)
        let vm = SessionListViewModel(
            database: try SeshctlDatabase.temporary(), enableGC: false,
            openWebUIReader: OpenWebUIChatReader(databaseURL: openWebUI.databaseURL),
            openCodeReader: OpenCodeSessionReader(databaseURL: openCode.databaseURL))
        vm.refresh()
        let titles = Dictionary(uniqueKeysWithValues: vm.sessions.map { ($0.tool, vm.titlesById[$0.id]) })
        #expect(titles == [.openCode: "From OpenCode", .openWebUI: "From Open WebUI"])
    }

    @Test("a missing database leaves existing rows alone; without a reader nothing is read")
    @MainActor
    func missingDatabaseKeepsRows() throws {
        let db = try SeshctlDatabase.temporary()
        try db.syncPolledSessions(
            [PolledSession(id: "ses_kept", directory: "/repo", createdAt: Date(), updatedAt: Date())],
            tool: .openCode, hostAppBundleId: OpenCode.bundleId, hostAppName: OpenCode.appName)
        let reader = OpenCodeSessionReader(databaseURL: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/opencode.db"))
        SessionListViewModel(database: db, enableGC: false, openCodeReader: reader).refresh()
        SessionListViewModel(database: db, enableGC: false).refresh()
        #expect(try db.listSessions(limit: 10).map(\.conversationId) == ["ses_kept"])
    }

    @Test("x on an OpenCode row ends it, and it stays ended until the session moves")
    @MainActor
    func killEndsRow() throws {
        let fixture = try OpenCodeFixture()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try fixture.addSession(id: "ses_a", updated: now - 60_000)
        let db = try SeshctlDatabase.temporary()
        let vm = SessionListViewModel(database: db, enableGC: false,
                                      openCodeReader: OpenCodeSessionReader(databaseURL: fixture.databaseURL))
        vm.refresh()
        vm.requestKill()
        #expect(vm.pendingKillSessionId == vm.sessions.first?.id)
        vm.confirmKill()
        #expect(try db.listSessions(limit: 10).first?.status == .stale)
        vm.refresh()
        #expect(try db.listSessions(limit: 10).first?.status == .stale)

        // OpenCode rewriting the session row (a rename) isn't use.
        try fixture.rename(sessionId: "ses_a", title: "Renamed", at: now + 30_000)
        SessionListViewModel(database: db, enableGC: false,
                             openCodeReader: OpenCodeSessionReader(databaseURL: fixture.databaseURL)).refresh()
        #expect(try db.listSessions(limit: 10).first?.status == .stale)

        // The session is used again: the row comes back.
        try fixture.addMessage(.user("back again", at: now + 60_000), sessionId: "ses_a")
        let reader = OpenCodeSessionReader(databaseURL: fixture.databaseURL)
        SessionListViewModel(database: db, enableGC: false, openCodeReader: reader).refresh()
        #expect(try db.listSessions(limit: 10).first?.status == .idle)

        // Fork isn't offered for OpenCode rows.
        vm.requestFork()
        #expect(vm.confirmFork() == nil)
    }

    // MARK: - Repo and branch

    /// A git cache whose lookups resolve inline, in order.
    @MainActor
    private static func inlineGitCache(ttl: TimeInterval = 60, _ results: [GitContext]) -> GitContextCache {
        var remaining = results
        return GitContextCache(ttl: ttl) { _, done in
            done(remaining.isEmpty ? nil : remaining.removeFirst())
        }
    }

    @Test("an OpenCode row joins a Claude row's repo group, so they share a color")
    @MainActor
    func sharesRepoGroupWithClaude() throws {
        let fixture = try OpenCodeFixture()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try fixture.addSession(id: "ses_a", directory: "/Users/me/assistant", updated: now - 30_000)
        let db = try SeshctlDatabase.temporary()
        _ = try db.startSession(tool: .claude, directory: "/Users/me/assistant/.claude/worktrees/x",
                                pid: Int(getpid()), conversationId: "claude-conv",
                                gitRepoName: "assistant", gitBranch: "x")
        let vm = SessionListViewModel(
            database: db, enableGC: false,
            openCodeReader: OpenCodeSessionReader(databaseURL: fixture.databaseURL),
            gitContextCache: Self.inlineGitCache([GitContext(repoName: "assistant", branch: "main")]))
        vm.refresh()

        let openCode = try #require(vm.sessions.first { $0.tool == .openCode })
        let claude = try #require(vm.sessions.first { $0.tool == .claude })
        // The repo color is keyed on gitRepoName, so equal names mean one color.
        #expect(openCode.gitRepoName == claude.gitRepoName)
        #expect(openCode.gitBranch == "main")
        let group = try #require(vm.treeGroups.first { $0.name == "assistant" })
        #expect(group.isRepo)
        #expect(Set(group.rows.map(\.id)) == [openCode.id, claude.id])
    }

    @Test("a branch switch shows up after the TTL even though OpenCode's database didn't change")
    @MainActor
    func branchRefreshesWithoutDatabaseChange() throws {
        let fixture = try OpenCodeFixture()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try fixture.addSession(id: "ses_a", directory: "/Users/me/assistant", updated: now - 30_000)
        let reader = OpenCodeSessionReader(databaseURL: fixture.databaseURL)
        // A zero TTL makes every refresh look the folder up again.
        let vm = SessionListViewModel(
            database: try SeshctlDatabase.temporary(), enableGC: false, openCodeReader: reader,
            gitContextCache: Self.inlineGitCache(ttl: 0, [
                GitContext(repoName: "assistant", branch: "main"),
                GitContext(repoName: "assistant", branch: "feature"),
            ]))
        vm.refresh()
        #expect(vm.sessions.first?.gitBranch == "main")
        vm.refresh()
        #expect(vm.sessions.first?.gitBranch == "feature")
        // The reader served its cached read the second time.
        #expect(reader.readCount == 1)
    }

    @Test("an Open WebUI chat with a working directory gets its repo too")
    @MainActor
    func openWebUIWorkingDirectoryGetsRepo() throws {
        let fixture = try OpenWebUIFixture()
        try fixture.addChat(id: "chat-a", title: "Chat", updated: Int64(Date().timeIntervalSince1970) - 30,
                            workingDirectory: "/Users/me/assistant")
        let vm = SessionListViewModel(
            database: try SeshctlDatabase.temporary(), enableGC: false,
            openWebUIReader: OpenWebUIChatReader(databaseURL: fixture.databaseURL),
            gitContextCache: Self.inlineGitCache([GitContext(repoName: "assistant", branch: "main")]))
        vm.refresh()
        #expect(vm.sessions.first?.gitRepoName == "assistant")
    }
}
