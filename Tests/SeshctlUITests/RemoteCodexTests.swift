import Foundation
import GRDB
import Testing
@testable import SeshctlCore
@testable import SeshctlUI

@MainActor
struct RemoteCodexTests {
    private func makeCatalog(in root: URL, thread: String, now: Date) throws -> DatabaseQueue {
        let dir = root.appendingPathComponent("sqlite")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let catalog = try DatabaseQueue(path: dir.appendingPathComponent("codex.db").path)
        let thread = UUID().uuidString.lowercased()
        try catalog.write { db in
            try db.execute(sql: """
                CREATE TABLE local_thread_catalog_hosts(host_id TEXT, host_kind TEXT);
                CREATE TABLE local_thread_catalog(host_id TEXT, thread_id TEXT, display_title TEXT,
                    cwd TEXT, git_branch TEXT, source_recency_at REAL, source_updated_at REAL,
                    missing_candidate INTEGER, source_kind TEXT);
                INSERT INTO local_thread_catalog_hosts VALUES ('local','local'), ('chat','chatgpt'),
                    ('remote-control:env_a','remote-control'), ('ssh:other','ssh');
                """)
            try db.execute(sql: """
                INSERT INTO local_thread_catalog
                SELECT host_id, ?, 'Build widget', '/work/project', 'feature', 0, ?, 0, 'vscode'
                FROM local_thread_catalog_hosts
                """, arguments: [thread, now.timeIntervalSince1970])
            try db.execute(sql: """
                UPDATE local_thread_catalog SET source_recency_at = ?, cwd = NULL, display_title = ''
                WHERE host_id = 'ssh:other'
                """, arguments: [now.timeIntervalSince1970 - 4000])
            try db.execute(sql: """
                INSERT INTO local_thread_catalog VALUES ('ssh:other','bad/path','bad',NULL,NULL,1,1,0,'cli');
                """)
        }
        return catalog
    }

    @Test func discoversFallbackCatalogAfterLaunch() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let reader = RemoteCodexReader(home: home, codexHome: nil)
        #expect(try reader.read().isEmpty)
        let id = UUID().uuidString
        _ = try makeCatalog(in: home.appendingPathComponent(".codex"), thread: id, now: Date())
        #expect(try reader.read().first?.url.lastPathComponent == id)
    }

    @Test func explicitCodexHomeTakesPrecedence() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try makeCatalog(in: home.appendingPathComponent(".agents"), thread: UUID().uuidString, now: Date())
        let custom = home.appendingPathComponent("custom")
        let reader = RemoteCodexReader(home: home, codexHome: custom.path)
        #expect(try reader.read().isEmpty)
        let id = UUID().uuidString
        _ = try makeCatalog(in: custom, thread: id, now: Date())
        #expect(try reader.read().first?.url.lastPathComponent == id)
    }

    @Test func connectedMachineCatalog() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let reader = RemoteCodexReader(home: home, codexHome: nil)
        #expect(try reader.read().isEmpty)
        let thread = UUID().uuidString.lowercased()
        let now = Date()
        let catalog = try makeCatalog(in: home.appendingPathComponent(".agents"), thread: thread, now: now)
        let threads = try reader.read(now: now)
        #expect(threads.count == 2)
        let first = try #require(threads.first)
        #expect(first.isRecent)
        #expect(first.folder == "project")
        #expect(threads.last?.title == "feature")
        #expect(first.id != threads.last?.id)
        #expect(try reader.read(now: now.addingTimeInterval(3601)).allSatisfy { !$0.isRecent })
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = SessionListViewModel(database: try .temporary(), enableGC: false, defaults: defaults,
                                      remoteCodexReader: reader)
        vm.refresh()
        #expect(vm.emptyState == nil)
        #expect(vm.remoteSessionCount == 1)
        #expect(vm.activeRows == [.remoteCodex(first)])
        vm.resetSelection()
        #expect(rowViewIdentity(for: .remoteCodex(first)) == first.id)
        let target = try #require(vm.prepareRemoteAction())
        let env = MockSystemEnvironment()
        SessionAction.execute(target: target, markRead: { _ in }, rememberFocused: { _ in },
                              dismiss: {}, environment: env)
        #expect(env.openedURLs.map(\.absoluteString) == ["codex://threads/\(thread)?hostId=remote-control:env_a"])
        #expect(env.shellCommands.isEmpty)

        #expect(vm.treeGroups.first?.rows == vm.activeRows)
        #expect(vm.closedRows.count == 1)
        #expect(vm.closedRows == vm.recentRows)
        vm.cycleSourceFilter()
        #expect(vm.orderedRows.isEmpty && vm.closedRows.isEmpty)
        vm.cycleSourceFilter()
        #expect(vm.orderedRows.count == 1)
        vm.enterSearch()
        vm.searchQuery = "project WIDGET feature"
        #expect(vm.orderedRows.map(\.id) == [first.id])
        vm.searchQuery = "no-match"
        #expect(vm.orderedRows.isEmpty)
        vm.exitSearch()
        try catalog.write { try $0.execute(sql: "UPDATE local_thread_catalog SET missing_candidate = 1") }
        vm.refresh()
        #expect(vm.activeRows.isEmpty && vm.closedRows.isEmpty)
    }
}
