import Foundation
import Testing

@testable import SeshctlCore
@testable import SeshctlRecall
@testable import SeshctlUI

@Suite("Open WebUI integration", .serialized)
struct OpenWebUIIntegrationTests {
    init() {
        // The server wait runs on a background queue in production; run it
        // inline so assertions see its result.
        SessionAction.openWebUIWaitExecutor = { $0() }
        SessionAction.openWebUISleep = { _ in }
    }

    private static let chatId = "abf8c785-3225-4438-8df2-087c6199e479"

    private static func session(tool: SessionTool = .openWebUI, conversationId: String? = chatId, status: SessionStatus = .idle) -> Session {
        Session(
            id: UUID().uuidString, conversationId: conversationId, tool: tool, directory: "Open WebUI",
            launchDirectory: nil, hostWorkspaceFolder: nil, lastAsk: nil, lastReply: nil, status: status,
            pid: nil, hostAppBundleId: OpenWebUI.bundleId, hostAppName: OpenWebUI.appName, windowId: nil,
            transcriptPath: nil, gitRepoName: nil, gitBranch: nil, launchArgs: nil,
            startedAt: Date(), updatedAt: Date(), lastReadAt: nil)
    }

    /// A mock with no browsers running, so the browser path ends at
    /// `env.openURL`, and an Open WebUI config on port 3123. The server
    /// answers unless `serverUp` is false.
    private static func environment(serverUp: Bool = true) throws -> MockSystemEnvironment {
        let env = MockSystemEnvironment()
        env.runningApps = []
        env.localPortProbe = { $0 == 3123 && serverUp }
        let fixture = try OpenWebUIFixture()
        try #"{"localServer":{"port":3123}}"#.write(
            to: fixture.root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        env.openWebUIAppSupportRoot = fixture.root
        return env
    }

    private static let expectedURL = URL(string: "http://127.0.0.1:3123/c/\(chatId)")!

    private func run(_ target: SessionActionTarget, env: MockSystemEnvironment) -> (marked: [String], dismissed: Int) {
        var marked: [String] = []
        var dismissed = 0
        SessionAction.execute(
            target: target, markRead: { marked.append($0.id) }, rememberFocused: { _ in },
            dismiss: { dismissed += 1 }, environment: env, remoteBrowserCoordinator: nil)
        return (marked, dismissed)
    }

    // MARK: - Routing

    @Test("Enter on a live row opens the chat in the web UI and marks it read")
    @MainActor
    func activeRowOpensChat() throws {
        let env = try Self.environment()
        let session = Self.session()
        let result = run(.activeSession(session), env: env)
        #expect(env.openedURLs == [Self.expectedURL])
        #expect(result.marked == [session.id])
        #expect(result.dismissed == 1)
        #expect(env.executedScripts.allSatisfy { !$0.contains("System Events") })
    }

    @Test("Enter on a closed row opens the chat rather than resuming")
    @MainActor
    func inactiveRowOpensChat() throws {
        let env = try Self.environment()
        let result = run(.inactiveSession(Self.session(status: .completed)), env: env)
        #expect(env.openedURLs == [Self.expectedURL])
        #expect(result.dismissed == 1)
    }

    @Test("Enter on a History result opens the chat")
    @MainActor
    func historyResultOpensChat() throws {
        let env = try Self.environment()
        let recall = RecallResult(
            agent: "openwebui", role: "user", sessionId: Self.chatId, project: "Open WebUI",
            timestamp: 0, score: 1, resumeCmd: "", text: "hi")
        let result = run(.recallResult(recall, matchedSession: nil), env: env)
        #expect(env.openedURLs == [Self.expectedURL])
        #expect(result.marked.isEmpty)
        #expect(result.dismissed == 1)
    }

    @Test("an id that can't go in a URL raises the app instead")
    @MainActor
    func invalidIdRaisesApp() throws {
        let env = try Self.environment()
        let result = run(.activeSession(Self.session(conversationId: "../x")), env: env)
        #expect(env.openedURLs.isEmpty)
        #expect(Self.launches(env) == 1)
        #expect(result.dismissed == 1)
    }

    // MARK: - Deep link (desktop builds that register openwebui://)

    private static let deepLink = URL(string: "openwebui://c/\(chatId)")!

    @Test("desktop app handles openwebui://: Enter sends the deep link, not the browser")
    @MainActor
    func deepLinkWhenRegistered() throws {
        let env = try Self.environment(serverUp: false)
        env.openableSchemes = ["openwebui"]
        let session = Self.session()
        let result = run(.activeSession(session), env: env)
        #expect(env.openedURLs == [Self.deepLink])
        #expect(result.marked == [session.id])
        #expect(result.dismissed == 1)
        #expect(Self.launches(env) == 0)
        #expect(env.executedScripts.isEmpty)
    }

    @Test("deep link also covers closed rows and History results")
    @MainActor
    func deepLinkForClosedAndHistory() throws {
        let env = try Self.environment()
        env.openableSchemes = ["openwebui"]
        _ = run(.inactiveSession(Self.session(status: .completed)), env: env)
        let recall = RecallResult(
            agent: "openwebui", role: "user", sessionId: Self.chatId, project: "Open WebUI",
            timestamp: 0, score: 1, resumeCmd: "", text: "hi")
        _ = run(.recallResult(recall, matchedSession: nil), env: env)
        #expect(env.openedURLs == [Self.deepLink, Self.deepLink])
    }

    @Test("deep link with an invalid id just raises the app")
    @MainActor
    func deepLinkInvalidIdRaisesApp() throws {
        let env = try Self.environment()
        env.openableSchemes = ["openwebui"]
        let result = run(.activeSession(Self.session(conversationId: "../x")), env: env)
        #expect(env.openedURLs == [URL(string: "openwebui://open")!])
        #expect(result.dismissed == 1)
    }

    @Test("no app handles openwebui://: keep the browser path")
    @MainActor
    func noDeepLinkHandlerUsesBrowser() throws {
        let env = try Self.environment()
        env.openableSchemes = ["http"]
        _ = run(.activeSession(Self.session()), env: env)
        #expect(env.openedURLs == [Self.expectedURL])
    }

    private static func launches(_ env: MockSystemEnvironment) -> Int {
        env.shellCommands.filter { $0.0 == "/usr/bin/open" && $0.1 == ["-b", OpenWebUI.bundleId] }.count
    }

    @Test("server down: launch the app, then open the chat once the server answers")
    @MainActor
    func serverDownThenUp() throws {
        let env = try Self.environment()
        var probes = 0
        env.localPortProbe = { port in
            probes += 1
            return port == 3123 && probes >= 3
        }
        let result = run(.activeSession(Self.session()), env: env)
        #expect(Self.launches(env) == 1)
        #expect(env.openedURLs == [Self.expectedURL])
        #expect(result.dismissed == 1)
        #expect(probes == 3)
    }

    @Test("server never answers: the app is launched and no browser tab opens")
    @MainActor
    func serverNeverUp() throws {
        let env = try Self.environment(serverUp: false)
        var probes = 0
        env.localPortProbe = { _ in probes += 1; return false }
        let result = run(.inactiveSession(Self.session(status: .completed)), env: env)
        #expect(Self.launches(env) == 1)
        #expect(env.openedURLs.isEmpty)
        #expect(result.dismissed == 1)
        let attempts = Int((SessionAction.openWebUIServerTimeout / SessionAction.openWebUIServerPollInterval).rounded(.up))
        #expect(probes == 1 + attempts)
    }

    @Test("server up: no launch")
    @MainActor
    func serverUpNoLaunch() throws {
        let env = try Self.environment()
        _ = run(.activeSession(Self.session()), env: env)
        #expect(Self.launches(env) == 0)
    }

    @Test("Enter through a real browser coordinator reaches the browser stack")
    @MainActor
    func throughCoordinator() throws {
        let env = try Self.environment()
        // Every browser script misses, and the default browser is pinned to
        // an unsupported one (nil), so the coordinator ends at `env.openURL`
        // whatever the host's default browser is.
        env.appleScriptOutputProvider = { _ in "" }
        var dismissed = 0
        let coordinator = RemoteBrowserCoordinator(defaultBrowserProvider: { nil })
        SessionAction.execute(
            target: .activeSession(Self.session()), markRead: { _ in }, rememberFocused: { _ in },
            dismiss: { dismissed += 1 }, environment: env, remoteBrowserCoordinator: coordinator)
        #expect(dismissed == 1)
        #expect(env.openedURLs == [Self.expectedURL])
        #expect(!env.executedScripts.contains { $0.contains("make new tab") })
    }

    @Test("fork isn't routed to Open WebUI")
    @MainActor
    func forkNotRouted() throws {
        let env = try Self.environment()
        let result = run(.forkSession(Self.session()), env: env)
        #expect(env.openedURLs.isEmpty)
        #expect(Self.launches(env) == 0)
        #expect(result.dismissed == 1)
    }

    @Test("a row with no chat id raises the app")
    @MainActor
    func missingChatId() throws {
        let env = try Self.environment()
        _ = run(.inactiveSession(Self.session(conversationId: nil)), env: env)
        #expect(env.openedURLs.isEmpty)
        #expect(Self.launches(env) == 1)
    }

    @Test("no resume command, display name and badge")
    func registries() {
        #expect(TerminalController.buildResumeCommand(session: Self.session()) == nil)
        #expect(SessionTool.openWebUI.agentDisplayName == "Open WebUI")
        #expect(AgentBadgeSpec.forAgent(.openWebUI).glyph == .letter("O"))
        let entry = HistoryEntry(agent: "openwebui", role: "user", sessionID: "c", project: "", timestamp: 0, text: "t", textHash: "h")
        #expect(RecallStack.resumeCommand(for: entry) == "")
    }

    // MARK: - View model

    @Test("refresh mirrors chats into rows with title and model")
    @MainActor
    func refreshMirrorsChats() throws {
        let fixture = try OpenWebUIFixture()
        let now = Int64(Date().timeIntervalSince1970)
        try fixture.addChat(id: "live", title: "Reaper design", updated: now - 30,
                            messages: OpenWebUIFixture.exchange(ask: "how", reply: "like this", at: now - 30))
        try fixture.addChat(id: "untitled", title: "New Chat", updated: now - 60, models: ["gpt-oss:20b"])
        let db = try SeshctlDatabase.temporary()
        let vm = SessionListViewModel(database: db, enableGC: false,
                                      openWebUIReader: OpenWebUIChatReader(databaseURL: fixture.databaseURL))
        vm.refresh()

        let live = try #require(vm.sessions.first { $0.conversationId == "live" })
        #expect(live.tool == .openWebUI)
        #expect(live.isActive)
        #expect(live.lastAsk == "how")
        #expect(live.lastReply == "like this")
        #expect(vm.titlesById[live.id] == "Reaper design")
        #expect(vm.modelsById[live.id] == "gemma3:12b")
        #expect(vm.activeRows.contains { $0.id == live.id })

        let untitled = try #require(vm.sessions.first { $0.conversationId == "untitled" })
        #expect(vm.titlesById[untitled.id] == nil)
        #expect(vm.modelsById[untitled.id] == "gpt-oss:20b")
    }

    @Test("reopening the panel reselects the Open WebUI chat that was opened")
    @MainActor
    func reselectsOpenedChat() throws {
        let db = try SeshctlDatabase.temporary()
        let now = Date()
        try db.syncOpenWebUIChats([
            OpenWebUIChat(id: "newest", createdAt: now, updatedAt: now.addingTimeInterval(-60)),
            OpenWebUIChat(id: "opened", createdAt: now, updatedAt: now.addingTimeInterval(-300)),
        ], now: now)
        let vm = SessionListViewModel(database: db, enableGC: false, focusMemoryWindow: 60)
        vm.refresh()
        let opened = try #require(vm.sessions.first { $0.conversationId == "opened" })
        #expect(vm.orderedRows.first?.id != opened.id)

        SessionAction.execute(
            target: .activeSession(opened), markRead: { _ in },
            rememberFocused: { vm.rememberFocusedSession($0) }, dismiss: {},
            environment: try Self.environment(), remoteBrowserCoordinator: nil)
        vm.selectedIndex = 0
        vm.resetSelection()
        #expect(vm.orderedRows[vm.selectedIndex].id == opened.id)
    }

    @Test("Enter on an Open WebUI row or matched History result remembers the row")
    @MainActor
    func remembersOpenedRow() throws {
        let env = try Self.environment()
        let session = Self.session(status: .completed)
        var remembered: [String] = []
        let recall = RecallResult(
            agent: "openwebui", role: "user", sessionId: Self.chatId, project: "Open WebUI",
            timestamp: 0, score: 1, resumeCmd: "", text: "hi")
        for target in [SessionActionTarget.activeSession(session), .inactiveSession(session),
                       .recallResult(recall, matchedSession: session), .recallResult(recall, matchedSession: nil)] {
            SessionAction.execute(
                target: target, markRead: { _ in }, rememberFocused: { remembered.append($0.id) },
                dismiss: {}, environment: env, remoteBrowserCoordinator: nil)
        }
        #expect(remembered == [session.id, session.id, session.id])
    }

    @Test("without a reader, refresh never touches Open WebUI")
    @MainActor
    func noReader() throws {
        let db = try SeshctlDatabase.temporary()
        let vm = SessionListViewModel(database: db, enableGC: false)
        vm.refresh()
        #expect(vm.sessions.isEmpty)
    }

    @Test("a failed sync is logged and the refresh carries on")
    @MainActor
    func syncFailureDoesNotBreakRefresh() throws {
        let fixture = try OpenWebUIFixture()
        let now = Int64(Date().timeIntervalSince1970)
        try fixture.addChat(id: "blocked", updated: now - 30)
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp/a", pid: Int(getpid()))
        try db.dbPool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER block_openwebui BEFORE INSERT ON sessions WHEN NEW.tool = 'openwebui'
                BEGIN SELECT RAISE(ABORT, 'blocked'); END
                """)
        }
        let vm = SessionListViewModel(database: db, enableGC: false,
                                      openWebUIReader: OpenWebUIChatReader(databaseURL: fixture.databaseURL))
        vm.refresh()
        #expect(vm.error == nil)
        #expect(vm.sessions.map(\.tool) == [.claude])
    }

    @Test("a missing database leaves existing rows alone")
    @MainActor
    func missingDatabaseKeepsRows() throws {
        let db = try SeshctlDatabase.temporary()
        try db.syncOpenWebUIChats([OpenWebUIChat(id: "kept", createdAt: Date(), updatedAt: Date())])
        let reader = OpenWebUIChatReader(databaseURL: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/webui.db"))
        let vm = SessionListViewModel(database: db, enableGC: false, openWebUIReader: reader)
        vm.refresh()
        #expect(vm.sessions.map(\.conversationId) == ["kept"])
    }
}
