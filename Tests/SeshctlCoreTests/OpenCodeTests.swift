import Foundation
import GRDB
import Testing

@testable import SeshctlCore

@Suite("OpenCode")
struct OpenCodeTests {
    private static let realId = "ses_dc119604dffeWZUDZGXqBGX5xb"
    /// "Now" for reader tests, in ms. Sessions are placed relative to it.
    private static let nowMs: Int64 = 1_800_000_000_000
    private static let now = Date(timeIntervalSince1970: Double(nowMs) / 1000)
    private static let minute: Int64 = 60_000
    private static let day: Int64 = 24 * 3_600_000

    private func read(_ fixture: OpenCodeFixture, limit: Int = 20) -> [PolledSession]? {
        OpenCodeSessionReader(databaseURL: fixture.databaseURL, limit: limit).sessions(now: Self.now)
    }

    // MARK: - Registry

    @Test("session ids: the app's own pattern, nothing shell- or URL-shaped")
    func sessionIds() {
        #expect(OpenCode.isValidSessionId(Self.realId))
        #expect(OpenCode.isValidSessionId("ses.a_b-9"))
        for bad in ["", "ses", "foo", "../x", "ses_a/../b", "ses_a..b", "ses_a b", "ses_a;rm -rf ~", "ses_a$(id)",
                    "ses_a`id`", "ses_a'b", "ses_a?x=1", "ses_a#b", "ses_é", "-s", "SES_abc",
                    "ses_" + String(repeating: "a", count: 253)] {
            #expect(!OpenCode.isValidSessionId(bad), "\(bad) should be rejected")
        }
        #expect(OpenCode.isValidSessionId("ses_" + String(repeating: "a", count: 252)))
    }

    @Test("deep link and resume command are built only from valid ids")
    func linksAndCommands() {
        #expect(OpenCode.sessionDeepLink(sessionId: Self.realId)?.absoluteString == "opencode://session/\(Self.realId)")
        #expect(OpenCode.resumeCommand(sessionId: Self.realId) == "opencode -s \(Self.realId)")
        #expect(OpenCode.sessionDeepLink(sessionId: "ses_a/../../b") == nil)
        #expect(OpenCode.resumeCommand(sessionId: "ses_a; rm -rf ~") == nil)
    }

    @Test("data root honors an absolute XDG_DATA_HOME only")
    func dataRoot() {
        #expect(OpenCode.dataRoot(environment: ["XDG_DATA_HOME": "/data"]).path == "/data/opencode")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(OpenCode.dataRoot(environment: [:]).path == home + "/.local/share/opencode")
        #expect(OpenCode.dataRoot(environment: ["XDG_DATA_HOME": "relative"]).path == home + "/.local/share/opencode")
        #expect(OpenCode.databaseURL(dataRoot: URL(fileURLWithPath: "/data/opencode")).path == "/data/opencode/opencode.db")
    }

    @Test("JSON helpers tolerate missing and malformed data")
    func jsonHelpers() {
        #expect(OpenCode.userText(fromData: #"{"text":"hi"}"#) == "hi")
        #expect(OpenCode.userText(fromData: #"{"text":"  "}"#) == nil)
        #expect(OpenCode.userText(fromData: "not json") == nil)
        #expect(OpenCode.userText(fromData: nil) == nil)
        #expect(OpenCode.modelId(fromJSON: #"{"id":"gpt-oss:20b","providerID":"ollama"}"#) == "gpt-oss:20b")
        #expect(OpenCode.modelId(fromJSON: #"["gpt"]"#) == nil)
        #expect(OpenCode.modelId(fromJSON: nil) == nil)
        #expect(OpenCode.assistantIsCompleted(messageData: #"{"time":{"created":1,"completed":2}}"#))
        #expect(!OpenCode.assistantIsCompleted(messageData: #"{"time":{"created":1}}"#))
        #expect(!OpenCode.assistantIsCompleted(messageData: #"{"time":{"completed":null}}"#))
        #expect(!OpenCode.assistantIsCompleted(messageData: "{}"))
        #expect(OpenCode.displayTitle("  Greeting ") == "Greeting")
        #expect(OpenCode.displayTitle(" ") == nil)
        // The placeholders OpenCode stores before it generates a title.
        #expect(OpenCode.displayTitle("New session - 2026-12-03T21:44:00.000Z") == nil)
        #expect(OpenCode.displayTitle("Child session - 2026-12-03T21:44:00.000Z") == nil)
        #expect(OpenCode.displayTitle("New session - planning notes") == "New session - planning notes")
        #expect(OpenCode.displayTitle("New session") == "New session")
        #expect(OpenCode.date(fromMillis: 1_500).timeIntervalSince1970 == 1.5)
    }

    @Test("assistant text: part rows first, inline content when there are none")
    func assistantText() {
        let inline = #"{"content":[{"type":"reasoning","text":"hmm"},{"type":"text","text":"a"},{"type":"tool","name":"x"},{"type":"text","text":"b"}]}"#
        #expect(OpenCode.assistantText(partText: "from rows", messageData: inline) == "from rows")
        #expect(OpenCode.assistantText(partText: nil, messageData: inline) == "a\nb")
        #expect(OpenCode.assistantText(partText: " ", messageData: #"{"content":[{"type":"tool"}]}"#) == nil)
        #expect(OpenCode.assistantText(partText: nil, messageData: "{}") == nil)
    }

    // MARK: - Reader

    @Test("reads a session's title, model, folder and last exchange")
    func readsSession() throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(
            id: Self.realId, directory: "/Users/me/repo", title: "Greeting",
            created: Self.nowMs - 10 * Self.minute, updated: Self.nowMs - Self.minute,
            busy: Self.nowMs - 2 * Self.minute, idle: Self.nowMs - Self.minute,
            messages: [
                .user("first ask", at: Self.nowMs - 9 * Self.minute),
                .assistant([.text("first reply")], at: Self.nowMs - 8 * Self.minute),
                .user("hello there", at: Self.nowMs - 2 * Self.minute),
                .assistant([.reasoning("thinking"), .text("Hi!"), .tool("read"), .text("How can I help?")],
                           at: Self.nowMs - Self.minute),
                Message(type: "idle", data: ["outcome": "succeeded"], time: Self.nowMs - Self.minute),
            ])
        let sessions = try #require(read(fixture))
        #expect(sessions == [PolledSession(
            id: Self.realId, title: "Greeting", model: "gpt-oss:20b", directory: "/Users/me/repo",
            createdAt: OpenCode.date(fromMillis: Self.nowMs - 10 * Self.minute),
            updatedAt: OpenCode.date(fromMillis: Self.nowMs - Self.minute),
            lastAsk: "hello there", lastReply: "Hi!\nHow can I help?", isGenerating: false)])
        #expect(sessions[0].sessionStatus(now: Self.now) == .idle)
    }

    private typealias Message = OpenCodeFixture.Message

    @Test("only top-level, non-archived, recent sessions; newest first; limit honored")
    func filters() throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_old", updated: Self.nowMs - 15 * Self.day)
        try fixture.addSession(id: "ses_a", updated: Self.nowMs - 3 * Self.minute)
        try fixture.addSession(id: "ses_child", parent: "ses_a", updated: Self.nowMs - Self.minute)
        try fixture.addSession(id: "ses_archived", updated: Self.nowMs - Self.minute, archived: Self.nowMs)
        try fixture.addSession(id: "ses_b", updated: Self.nowMs - 2 * Self.minute)
        try fixture.addSession(id: "ses_c", updated: Self.nowMs - 13 * Self.day)
        #expect(read(fixture)?.map(\.id) == ["ses_b", "ses_a", "ses_c"])
        #expect(read(fixture, limit: 2)?.map(\.id) == ["ses_b", "ses_a"])
    }

    @Test("the 20 are picked by activity, so rewritten idle sessions can't push out a running one")
    func picksByActivity() throws {
        let fixture = try OpenCodeFixture()
        // A long turn: its row was last written when it went busy 25 minutes
        // ago; only its reply's parts have moved since.
        try fixture.addSession(id: "ses_running", created: Self.nowMs - 30 * Self.minute,
                               updated: Self.nowMs - 25 * Self.minute, busy: Self.nowMs - 25 * Self.minute, messages: [
            .user("refactor", at: Self.nowMs - 25 * Self.minute),
            Message(type: "assistant", completed: false, parts: [.text("going")],
                    time: Self.nowMs - 25 * Self.minute, partsUpdated: Self.nowMs - 5_000),
        ])
        // Idle for hours, but OpenCode rewrote their rows a minute ago.
        for id in ["ses_quiet1", "ses_quiet2"] {
            try fixture.addSession(id: id, created: Self.nowMs - 6 * 60 * Self.minute, updated: Self.nowMs - Self.minute,
                                   busy: Self.nowMs - 5 * 60 * Self.minute, idle: Self.nowMs - 5 * 60 * Self.minute)
        }
        let sessions = try #require(read(fixture, limit: 2))
        #expect(sessions.first?.id == "ses_running")
        #expect(sessions.count == 2)
    }

    @Test("rows whose id couldn't go in a URL or command are dropped")
    func dropsInvalidIds() throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "../x", updated: Self.nowMs)
        try fixture.addSession(id: "foo", updated: Self.nowMs)
        try fixture.addSession(id: "ses_ok", updated: Self.nowMs)
        #expect(read(fixture)?.map(\.id) == ["ses_ok"])
    }

    @Test("reply: nil when the newest assistant message has only tool parts, or a newer prompt is pending")
    func replyRules() throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_tools", updated: Self.nowMs, messages: [
            .user("do it", at: Self.nowMs - 3_000),
            .assistant([.text("older narration")], at: Self.nowMs - 2_000),
            .assistant([.reasoning("plan"), .tool("bash")], at: Self.nowMs - 1_000, completed: false),
        ])
        try fixture.addSession(id: "ses_pending", updated: Self.nowMs - 1, messages:
            OpenCodeFixture.exchange(ask: "one", reply: "answer one", at: Self.nowMs - 5_000)
            + [.user("two", at: Self.nowMs - 1_000)])
        try fixture.addSession(id: "ses_empty", title: "  ", model: nil, updated: Self.nowMs - 2)
        let byId = Dictionary(uniqueKeysWithValues: try #require(read(fixture)).map { ($0.id, $0) })
        #expect(byId["ses_tools"]?.lastAsk == "do it")
        #expect(byId["ses_tools"]?.lastReply == nil)
        #expect(byId["ses_pending"]?.lastAsk == "two")
        #expect(byId["ses_pending"]?.lastReply == nil)
        #expect(byId["ses_empty"]?.lastAsk == nil)
        #expect(byId["ses_empty"]?.lastReply == nil)
        #expect(byId["ses_empty"]?.title == nil)
        #expect(byId["ses_empty"]?.model == nil)
    }

    @Test("reply falls back to parts stored inline in the message")
    func inlineParts() throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_inline", updated: Self.nowMs, messages: [
            .user("q", at: Self.nowMs - 2_000),
            Message(type: "assistant", data: [
                "time": ["created": 1, "completed": 2],
                "content": [["type": "reasoning", "text": "hm"], ["type": "text", "text": "inline answer"]],
            ], time: Self.nowMs - 1_000),
        ])
        #expect(read(fixture)?.first?.lastReply == "inline answer")
    }

    @Test("a blank directory falls back to the app's name")
    func blankDirectory() throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_a", directory: "", updated: Self.nowMs)
        #expect(read(fixture)?.first?.directory == "OpenCode")
    }

    @Test("status: working while busy, idle within the hour, completed after")
    func status() throws {
        let fixture = try OpenCodeFixture()
        // Busy since a minute ago, never idle.
        try fixture.addSession(id: "ses_busy", updated: Self.nowMs - Self.minute, busy: Self.nowMs - Self.minute)
        // Busy again after its last idle.
        try fixture.addSession(id: "ses_rebusy", updated: Self.nowMs - Self.minute,
                               busy: Self.nowMs - Self.minute, idle: Self.nowMs - 5 * Self.minute)
        // The app quit mid-turn 20 minutes ago: nothing has moved since.
        try fixture.addSession(id: "ses_abandoned", updated: Self.nowMs - 20 * Self.minute, busy: Self.nowMs - 20 * Self.minute)
        // Abandoned long enough to be completed.
        try fixture.addSession(id: "ses_gone", updated: Self.nowMs - 90 * Self.minute, busy: Self.nowMs - 90 * Self.minute)
        try fixture.addSession(id: "ses_idle", updated: Self.nowMs - 30 * Self.minute,
                               busy: Self.nowMs - 31 * Self.minute, idle: Self.nowMs - 30 * Self.minute)
        try fixture.addSession(id: "ses_done", updated: Self.nowMs - 2 * 60 * Self.minute,
                               busy: Self.nowMs - 3 * 60 * Self.minute, idle: Self.nowMs - 2 * 60 * Self.minute)
        let status = Dictionary(uniqueKeysWithValues: try #require(read(fixture)).map { ($0.id, $0.sessionStatus(now: Self.now)) })
        #expect(status == [
            "ses_busy": .working, "ses_rebusy": .working, "ses_abandoned": .idle,
            "ses_gone": .completed, "ses_idle": .idle, "ses_done": .completed,
        ])
    }

    @Test("a long turn stays working while its reply keeps producing output")
    func longTurnStaysWorking() throws {
        let fixture = try OpenCodeFixture()
        // The turn began 25 minutes ago. Neither the session row nor the
        // reply's message row has been touched since; only the reply's parts
        // were, a few seconds ago.
        try fixture.addSession(id: "ses_long", updated: Self.nowMs - 25 * Self.minute, busy: Self.nowMs - 25 * Self.minute, messages: [
            .user("refactor everything", at: Self.nowMs - 25 * Self.minute),
            Message(type: "assistant", completed: false, parts: [.text("still going")],
                    time: Self.nowMs - 25 * Self.minute, partsUpdated: Self.nowMs - 5_000),
        ])
        let session = try #require(read(fixture)?.first)
        #expect(session.updatedAt == OpenCode.date(fromMillis: Self.nowMs - 5_000))
        #expect(session.sessionStatus(now: Self.now) == .working)
    }

    @Test("a session row written without new messages isn't activity")
    func sessionRowWriteIsNotActivity() throws {
        let fixture = try OpenCodeFixture()
        // Last turn ended 5 hours ago; OpenCode touched the session row a
        // minute ago without adding anything (seen on the desktop app).
        try fixture.addSession(id: "ses_quiet", created: Self.nowMs - 302 * Self.minute, updated: Self.nowMs - Self.minute,
                               busy: Self.nowMs - 301 * Self.minute, idle: Self.nowMs - 300 * Self.minute,
                               messages: OpenCodeFixture.exchange(ask: "q", reply: "r", at: Self.nowMs - 300 * Self.minute))
        let session = try #require(read(fixture)?.first)
        #expect(session.updatedAt == OpenCode.date(fromMillis: Self.nowMs - 300 * Self.minute))
        #expect(session.sessionStatus(now: Self.now) == .completed)
    }

    @Test("missing database: nil")
    func missingDatabase() {
        let reader = OpenCodeSessionReader(databaseURL: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/opencode.db"))
        #expect(reader.sessions(now: Self.now) == nil)
        #expect(reader.readCount == 0)
    }

    @Test("a file that isn't a database, or lacks the tables: nil")
    func malformedDatabase() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-bad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let garbage = dir.appendingPathComponent("opencode.db")
        try Data("this is not sqlite".utf8).write(to: garbage)
        #expect(OpenCodeSessionReader(databaseURL: garbage).sessions(now: Self.now) == nil)

        // A schema this reader doesn't know (OpenCode renamed the table).
        let other = dir.appendingPathComponent("renamed.db")
        try DatabaseQueue(path: other.path).write { db in
            try db.execute(sql: "CREATE TABLE session_v3 (id text PRIMARY KEY)")
        }
        #expect(OpenCodeSessionReader(databaseURL: other).sessions(now: Self.now) == nil)
    }

    @Test("an unchanged database is served from the cache; a write is read again")
    func cache() throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_a", updated: Self.nowMs)
        let reader = OpenCodeSessionReader(databaseURL: fixture.databaseURL)
        #expect(reader.sessions(now: Self.now)?.map(\.id) == ["ses_a"])
        #expect(reader.sessions(now: Self.now)?.map(\.id) == ["ses_a"])
        #expect(reader.readCount == 1)

        try fixture.addSession(id: "ses_b", updated: Self.nowMs + 1)
        // Make sure the change is visible in the mtime even on a coarse clock.
        let later = Date().addingTimeInterval(5)
        for suffix in ["", "-wal"] {
            try? FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: fixture.databaseURL.path + suffix)
        }
        #expect(reader.sessions(now: Self.now)?.map(\.id) == ["ses_b", "ses_a"])
        #expect(reader.readCount == 2)
    }

    @Test("the reader identifies itself as OpenCode's desktop app")
    func sourceIdentity() {
        let reader = OpenCodeSessionReader(databaseURL: URL(fileURLWithPath: "/x"))
        #expect(reader.tool == .openCode)
        #expect(reader.hostAppBundleId == "ai.opencode.desktop")
        #expect(reader.hostAppName == "OpenCode")
        #expect(SessionTool.openCode.rawValue == "opencode")
    }

    // MARK: - Shared sync

    private func polled(
        _ id: String, updated: TimeInterval, reply: String? = "r", generating: Bool = false
    ) -> PolledSession {
        PolledSession(
            id: id, title: "T", model: "m", directory: "/repo", createdAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: updated), lastAsk: "q", lastReply: reply, isGenerating: generating)
    }

    @discardableResult
    private func sync(_ db: SeshctlDatabase, _ sessions: [PolledSession], now: TimeInterval) throws -> Int {
        try db.syncPolledSessions(sessions, tool: .openCode, hostAppBundleId: OpenCode.bundleId,
                                  hostAppName: OpenCode.appName, now: Date(timeIntervalSince1970: now))
    }

    private func rows(_ db: SeshctlDatabase, tool: SessionTool = .openCode) throws -> [Session] {
        try db.listSessions(limit: 100, tool: tool)
    }

    @Test("sync inserts one read, pid-less row per session, hosted by the desktop app")
    func syncInserts() throws {
        let db = try SeshctlDatabase.temporary()
        #expect(try sync(db, [polled("ses_a", updated: 9_990)], now: 10_000) == 1)
        let row = try #require(try rows(db).first)
        #expect(row.tool == .openCode)
        #expect(row.conversationId == "ses_a")
        #expect(row.pid == nil)
        #expect(row.status == .idle)
        #expect(row.directory == "/repo")
        #expect(row.lastAsk == "q")
        #expect(row.lastReply == "r")
        #expect(row.hostAppBundleId == "ai.opencode.desktop")
        #expect(row.hostAppName == "OpenCode")
        #expect(row.lastReadAt == row.updatedAt)
        #expect(try sync(db, [polled("ses_a", updated: 9_990)], now: 10_000) == 0)
    }

    @Test("sync updates the row in place as the session works and finishes")
    func syncUpdatesInPlace() throws {
        let db = try SeshctlDatabase.temporary()
        try sync(db, [polled("ses_a", updated: 9_000)], now: 9_000)
        let id = try #require(try rows(db).first?.id)
        try sync(db, [polled("ses_a", updated: 9_500, reply: "streaming", generating: true)], now: 9_501)
        var row = try #require(try rows(db).first)
        #expect(row.id == id)
        #expect(row.status == .working)
        #expect(row.lastReply == "streaming")
        try sync(db, [polled("ses_a", updated: 9_600, reply: "done")], now: 9_600 + 3_700)
        row = try #require(try rows(db).first)
        #expect(row.id == id)
        #expect(row.status == .completed)
        #expect(try rows(db).count == 1)
    }

    @Test("a row ended with x stays ended until the session has newer activity")
    func userEndedStaysEnded() throws {
        let db = try SeshctlDatabase.temporary()
        try sync(db, [polled("ses_a", updated: 9_000)], now: 9_010)
        let id = try #require(try rows(db).first?.id)
        try db.dbPool.write { db in
            try db.execute(sql: "UPDATE sessions SET status = 'stale', updated_at = ? WHERE id = ?",
                           arguments: [Date(timeIntervalSince1970: 9_020), id])
        }
        try sync(db, [polled("ses_a", updated: 9_000)], now: 9_030)
        #expect(try rows(db).first?.status == .stale)
        try sync(db, [polled("ses_a", updated: 9_100)], now: 9_101)
        #expect(try rows(db).first?.status == .idle)
    }

    @Test("a session that leaves the window loses its row")
    func syncDeletes() throws {
        let db = try SeshctlDatabase.temporary()
        try sync(db, [polled("ses_a", updated: 9_990), polled("ses_b", updated: 9_980)], now: 10_000)
        #expect(try sync(db, [polled("ses_b", updated: 9_980)], now: 10_000) == 1)
        #expect(try rows(db).map(\.conversationId) == ["ses_b"])
    }

    @Test("each polled tool's sync leaves the other tool's rows alone")
    func toolsAreIsolated() throws {
        let db = try SeshctlDatabase.temporary()
        let now = Date(timeIntervalSince1970: 10_000)
        try db.syncOpenWebUIChats([OpenWebUIChat(id: "chat", createdAt: now, updatedAt: now)], now: now)
        // Same id under both tools: they still own separate rows.
        try sync(db, [polled("ses_a", updated: 9_990), polled("chat", updated: 9_990)], now: 10_000)
        #expect(try rows(db, tool: .openWebUI).map(\.conversationId) == ["chat"])
        #expect(Set(try rows(db).compactMap(\.conversationId)) == ["ses_a", "chat"])

        // Emptying one tool deletes only its rows.
        try sync(db, [], now: 10_000)
        #expect(try rows(db).isEmpty)
        #expect(try rows(db, tool: .openWebUI).map(\.hostAppBundleId) == [OpenWebUI.bundleId])
        try sync(db, [polled("ses_a", updated: 9_990)], now: 10_000)
        try db.syncOpenWebUIChats([], now: now)
        #expect(try rows(db, tool: .openWebUI).isEmpty)
        #expect(try rows(db).map(\.conversationId) == ["ses_a"])
    }

    // MARK: - Git context

    @Test("the reader leaves repo and branch to the view model")
    func readerLeavesGitContextEmpty() throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_a", directory: NSTemporaryDirectory(), updated: Self.nowMs - Self.minute)
        let session = try #require(read(fixture)?.first)
        #expect(session.gitRepoName == nil)
        #expect(session.gitBranch == nil)
    }

    @Test("sync stores the repo and branch, and updates the branch in place")
    func syncStoresGitContext() throws {
        let db = try SeshctlDatabase.temporary()
        var session = polled("ses_a", updated: 9_990)
        session.gitRepoName = "assistant"
        session.gitBranch = "main"
        try sync(db, [session], now: 10_000)
        var row = try #require(try rows(db).first)
        #expect(row.gitRepoName == "assistant")
        #expect(row.gitBranch == "main")
        session.gitBranch = "feature"
        #expect(try sync(db, [session], now: 10_000) == 1)
        row = try #require(try rows(db).first)
        #expect(row.gitBranch == "feature")
        #expect(try sync(db, [session], now: 10_000) == 0)
    }

    @Test("an existing row without a repo gets one on the next sync (upgrade path)")
    func syncFillsRepoOnExistingRow() throws {
        let db = try SeshctlDatabase.temporary()
        try sync(db, [polled("ses_a", updated: 9_990)], now: 10_000)
        let id = try #require(try rows(db).first?.id)
        #expect(try rows(db).first?.gitRepoName == nil)
        var session = polled("ses_a", updated: 9_990)
        session.gitRepoName = "assistant"
        session.gitBranch = "main"
        #expect(try sync(db, [session], now: 10_000) == 1)
        let row = try #require(try rows(db).first)
        #expect(row.id == id)
        #expect(row.gitRepoName == "assistant")
        #expect(row.gitBranch == "main")
    }

    @Test("a sync without a repo keeps the row's last known repo and branch")
    func syncKeepsLastKnownRepo() throws {
        let db = try SeshctlDatabase.temporary()
        var session = polled("ses_a", updated: 9_990)
        session.gitRepoName = "assistant"
        session.gitBranch = "main"
        try sync(db, [session], now: 10_000)
        #expect(try sync(db, [polled("ses_a", updated: 9_990)], now: 10_000) == 0)
        let row = try #require(try rows(db).first)
        #expect(row.gitRepoName == "assistant")
        #expect(row.gitBranch == "main")
    }
}
