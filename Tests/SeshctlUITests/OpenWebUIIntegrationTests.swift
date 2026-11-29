import Foundation
import Testing

@testable import SeshctlCore
@testable import SeshctlRecall
@testable import SeshctlUI

@Suite("Open WebUI integration", .serialized)
struct OpenWebUIIntegrationTests {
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
    /// `env.openURL`, and an Open WebUI config on port 3123.
    private static func environment() throws -> MockSystemEnvironment {
        let env = MockSystemEnvironment()
        env.runningApps = []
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
        #expect(env.activatedApps == [OpenWebUI.bundleId])
        #expect(result.dismissed == 1)
    }

    @Test("fork and other tools are not routed to Open WebUI")
    func routingScope() {
        #expect(SessionAction.openWebUIChat(for: .forkSession(Self.session())) == nil)
        #expect(SessionAction.openWebUIChat(for: .activeSession(Self.session(tool: .claude))) == nil)
        #expect(SessionAction.openWebUIChat(for: .openRemote(Self.expectedURL)) == nil)
        let claudeResult = RecallResult(agent: "claude", role: "user", sessionId: "x", project: "/tmp",
                                        timestamp: 0, score: 1, resumeCmd: "claude --resume x", text: "hi")
        #expect(SessionAction.openWebUIChat(for: .recallResult(claudeResult, matchedSession: nil)) == nil)
        #expect(SessionAction.openWebUIChat(for: .inactiveSession(Self.session(conversationId: nil)))?.chatId == "")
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

    @Test("without a reader, refresh never touches Open WebUI")
    @MainActor
    func noReader() throws {
        let db = try SeshctlDatabase.temporary()
        let vm = SessionListViewModel(database: db, enableGC: false)
        vm.refresh()
        #expect(vm.sessions.isEmpty)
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
