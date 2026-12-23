import Foundation
import GRDB

public struct SeshctlDatabase: Sendable {
    /// Exposed publicly so sibling modules (notably `SeshctlRecall`) can run
    /// transactions against the same on-disk store without going through
    /// `SeshctlDatabase`'s session-centric helpers. Keeping a single
    /// `DatabasePool` per process is load-bearing for WAL concurrency.
    public let dbPool: DatabasePool

    /// Opens (or creates) the database at the given path with WAL mode.
    public init(path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        var config = Configuration()
        // Every hook is its own process, so writes collide: the desktop app
        // fires SessionStart and UserPromptSubmit in the same second. GRDB's
        // default fails a colliding write at once (SQLITE_BUSY); a hook that
        // fails is silent, and a lost start left a row with no conversation
        // id. Wait instead. Steady-state writes are short (the longest is a
        // 500-row History insert); a long migration after an upgrade can
        // still outlast this.
        config.busyMode = .timeout(3)
        config.prepareDatabase { db in
            // WAL mode for concurrent read/write safety
            try db.execute(sql: "PRAGMA journal_mode = WAL")
        }

        dbPool = try DatabasePool(path: path, configuration: config)
        try migrate()
    }

    /// Creates a temporary file-backed database for testing.
    public static func temporary() throws -> SeshctlDatabase {
        let path = NSTemporaryDirectory() + "seshctl-test-\(UUID().uuidString).db"
        return try SeshctlDatabase(path: path)
    }

    private init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    private func migrate() throws {
        try Self.makeMigrator().migrate(dbPool)
    }

    /// Every schema migration, in order. Internal so tests can migrate a
    /// database part of the way (`migrate(_:upTo:)`), seed it as an older
    /// build would have left it, and then run the rest.
    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_create_sessions") { db in
            try db.create(table: "sessions") { t in
                t.column("id", .text).primaryKey()
                t.column("conversation_id", .text)
                t.column("tool", .text).notNull()
                t.column("directory", .text).notNull()
                t.column("last_ask", .text)
                t.column("status", .text).notNull().defaults(to: "idle")
                t.column("pid", .integer)
                t.column("window_id", .text)
                t.column("started_at", .datetime).notNull()
                t.column("updated_at", .datetime).notNull()
            }

            try db.create(
                index: "idx_sessions_updated_at", on: "sessions",
                columns: ["updated_at"])
            try db.create(
                index: "idx_sessions_status", on: "sessions",
                columns: ["status"])
            try db.create(
                index: "idx_sessions_conversation", on: "sessions",
                columns: ["conversation_id"])
            try db.create(
                index: "idx_sessions_pid_tool", on: "sessions",
                columns: ["pid", "tool"])
        }

        migrator.registerMigration("v2_add_host_app") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "host_app_bundle_id", .text)
                t.add(column: "host_app_name", .text)
            }
        }

        migrator.registerMigration("v3_add_transcript_path") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "transcript_path", .text)
            }
        }

        migrator.registerMigration("v4_add_last_read_at") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "last_read_at", .datetime)
            }
            // Mark all existing sessions as read so upgrades don't flood with unread tags
            try db.execute(sql: "UPDATE sessions SET last_read_at = updated_at")
        }

        migrator.registerMigration("v5_add_git_info") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "git_repo_name", .text)
                t.add(column: "git_branch", .text)
            }
        }

        migrator.registerMigration("v6_add_last_reply") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "last_reply", .text)
            }
        }

        migrator.registerMigration("v7") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "launch_args", .text)
            }
        }

        migrator.registerMigration("v8_add_launch_directory") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "launch_directory", .text)
            }
            try db.execute(sql: "UPDATE sessions SET launch_directory = directory WHERE launch_directory IS NULL")
        }

        migrator.registerMigration("v9_add_host_workspace_folder") { db in
            try db.alter(table: "sessions") { t in
                t.add(column: "host_workspace_folder", .text)
            }
        }

        migrator.registerMigration("v10_create_remote_claude_code_sessions") { db in
            try db.create(table: "remote_claude_code_sessions") { t in
                t.column("id", .text).primaryKey()
                t.column("title", .text).notNull()
                t.column("model", .text).notNull()
                t.column("repo_url", .text)
                t.column("branches", .text).notNull().defaults(to: "[]")
                t.column("status", .text).notNull()
                t.column("worker_status", .text).notNull()
                t.column("connection_status", .text).notNull()
                t.column("last_event_at", .datetime).notNull()
                t.column("created_at", .datetime).notNull()
                t.column("unread", .boolean).notNull()
            }
            try db.create(
                index: "idx_remote_claude_last_event_at",
                on: "remote_claude_code_sessions",
                columns: ["last_event_at"])
        }

        migrator.registerMigration("v11_add_remote_last_read_at") { db in
            try db.alter(table: "remote_claude_code_sessions") { t in
                t.add(column: "last_read_at", .datetime)
            }
        }

        migrator.registerMigration("v12_add_remote_environment_kind") { db in
            // Nullable at migration time so existing rows keep working; the
            // next API refresh backfills every row. `"bridge"` means the
            // session was imported from a local CLI; native claude.ai
            // sessions have a different (still-unobserved) value that will
            // flow through untouched.
            try db.alter(table: "remote_claude_code_sessions") { t in
                t.add(column: "environment_kind", .text).notNull().defaults(to: "")
            }
        }

        // v13: native-recall tables. Backs `SeshctlRecall.VectorStore` +
        // `Indexer`. Dedup is keyed on the COMPOSITE
        // `(text_hash, agent, session_id)` so that identical content from
        // different sessions both get indexed (e.g. a one-word reply like
        // "ok" appearing in many different chats) while same-session
        // re-walks collapse to a single row. `recall_embeddings.vector` is
        // a raw FP32 little-endian byte buffer (384 floats = 1536 bytes)
        // keyed by `entry_id` with FK cascade so wiping `recall_entries`
        // clears the embeddings too.
        migrator.registerMigration("v13_create_recall_tables") { db in
            try db.create(table: "recall_entries") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("agent", .text).notNull()
                t.column("role", .text).notNull()
                t.column("session_id", .text).notNull()
                t.column("project", .text).notNull()
                t.column("timestamp", .double).notNull()
                t.column("text", .text).notNull()
                t.column("text_hash", .text).notNull()
                t.uniqueKey(["text_hash", "agent", "session_id"])
            }
            try db.create(table: "recall_embeddings") { t in
                t.column("entry_id", .integer)
                    .primaryKey()
                    .references("recall_entries", onDelete: .cascade)
                t.column("vector", .blob).notNull()
            }
            try db.create(table: "recall_cursors") { t in
                t.column("adapter_name", .text).primaryKey()
                t.column("cursor_json", .text).notNull()
                t.column("updated_at", .double).notNull()
            }
            try db.create(
                index: "recall_entries_timestamp", on: "recall_entries",
                columns: ["timestamp"])
            try db.create(
                index: "recall_entries_agent", on: "recall_entries",
                columns: ["agent"])
        }

        // v14: rebuild the recall_* tables so dev machines that already
        // ran the old v13 (with `text_hash UNIQUE`) get promoted to the
        // composite-UNIQUE schema. On fresh installs v14 is wasteful but
        // safe — it drops a table just created and recreates an identical
        // one. No data preservation is needed because the recall_* tables
        // are brand new in this PR and the index is rebuilt from
        // transcripts on first search after migration.
        migrator.registerMigration("v14_rebuild_recall_tables_for_composite_unique") { db in
            // FK cascade on `recall_embeddings.entry_id` clears embeddings
            // when entries drop. The defensive DROP on recall_embeddings
            // covers dev machines where cascade may not have fired.
            try db.execute(sql: "DROP TABLE IF EXISTS recall_entries")
            try db.execute(sql: "DROP TABLE IF EXISTS recall_embeddings")
            try db.execute(sql: "DROP TABLE IF EXISTS recall_cursors")

            try db.create(table: "recall_entries") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("agent", .text).notNull()
                t.column("role", .text).notNull()
                t.column("session_id", .text).notNull()
                t.column("project", .text).notNull()
                t.column("timestamp", .double).notNull()
                t.column("text", .text).notNull()
                t.column("text_hash", .text).notNull()
                t.uniqueKey(["text_hash", "agent", "session_id"])
            }
            try db.create(table: "recall_embeddings") { t in
                t.column("entry_id", .integer)
                    .primaryKey()
                    .references("recall_entries", onDelete: .cascade)
                t.column("vector", .blob).notNull()
            }
            try db.create(table: "recall_cursors") { t in
                t.column("adapter_name", .text).primaryKey()
                t.column("cursor_json", .text).notNull()
                t.column("updated_at", .double).notNull()
            }
            try db.create(
                index: "recall_entries_timestamp", on: "recall_entries",
                columns: ["timestamp"])
            try db.create(
                index: "recall_entries_agent", on: "recall_entries",
                columns: ["agent"])
        }

        // Titles the user picked with `t`. Keyed by conversation, not session
        // row, because every resume creates a new row and a per-row title
        // would vanish on the next reopen.
        migrator.registerMigration("v15_create_conversation_titles") { db in
            try db.create(table: "conversation_titles") { t in
                t.column("conversation_id", .text).notNull()
                t.column("tool", .text).notNull()
                t.column("title", .text).notNull()
                t.column("updated_at", .double).notNull()
                t.primaryKey(["conversation_id", "tool"])
            }
        }

        // Full-text index over recall_entries.text, backing the panel's
        // keyword history search. External-content table: the text lives
        // once, in recall_entries; triggers keep the index in step with
        // inserts, deletes and updates. `prefix='2 3'` makes the
        // as-you-type prefix queries cheap. The rebuild indexes whatever
        // the recall indexer already stored.
        // External-content FTS5 over `recall_entries.text`, kept in step by
        // triggers. Any future migration that drops or recreates
        // `recall_entries` must also drop, recreate and 'rebuild'
        // `recall_fts`: dropping the content table doesn't error, it
        // silently orphans the index. Builds before v16 still run the old
        // drift check, so a downgrade wipes the index, deleted-transcript
        // history included.
        migrator.registerMigration("v16_create_recall_fts") { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE recall_fts USING fts5(
                    text,
                    content='recall_entries',
                    content_rowid='id',
                    tokenize='unicode61 remove_diacritics 2',
                    prefix='2 3'
                );
                CREATE TRIGGER recall_entries_fts_ai AFTER INSERT ON recall_entries BEGIN
                    INSERT INTO recall_fts(rowid, text) VALUES (new.id, new.text);
                END;
                CREATE TRIGGER recall_entries_fts_ad AFTER DELETE ON recall_entries BEGIN
                    INSERT INTO recall_fts(recall_fts, rowid, text) VALUES ('delete', old.id, old.text);
                END;
                CREATE TRIGGER recall_entries_fts_au AFTER UPDATE ON recall_entries BEGIN
                    INSERT INTO recall_fts(recall_fts, rowid, text) VALUES ('delete', old.id, old.text);
                    INSERT INTO recall_fts(rowid, text) VALUES (new.id, new.text);
                END;
                INSERT INTO recall_fts(recall_fts) VALUES ('rebuild');
                """)
        }

        // Truncate messages stored before the index capped text length
        // (`HistoryEntry.maxStoredTextLength`, 100k characters). A 20 MB
        // pasted capture made FTS5's `snippet()` take ~40s. The update
        // trigger re-indexes the shortened rows.
        migrator.registerMigration("v17_truncate_oversized_recall_text") { db in
            try db.execute(sql: Self.truncateOversizedRecallTextSQL)
        }

        // Session titles for History rows. Claude Code deletes transcripts
        // after 30 days, taking their `ai-title` with them, so the indexer
        // keeps a copy. Clearing the Claude cursor makes the next text pass
        // re-read every transcript still on disk to backfill titles;
        // entries it already holds are skipped by the dedup key. Sessions
        // with no title get a first-message name instead (v20).
        migrator.registerMigration("v18_create_recall_titles") { db in
            try db.execute(sql: """
                CREATE TABLE recall_titles (
                    agent TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    ai_title TEXT,
                    custom_title TEXT,
                    PRIMARY KEY (agent, session_id)
                );
                CREATE INDEX recall_entries_session ON recall_entries (agent, session_id, timestamp);
                DELETE FROM recall_cursors WHERE adapter_name = 'claude';
                """)
        }

        // Full-text index over session titles, so History search matches a
        // session by its name as well as its messages. One row per title:
        // Claude's ai-title and custom-title (`recall_titles`) and titles
        // picked with `t` (`conversation_titles`, whose `tool` values are
        // the recall `agent` strings). Triggers keep it in step; the
        // INSERT...SELECTs index titles stored before it existed.
        migrator.registerMigration("v19_create_title_fts") { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE title_fts USING fts5(
                    title,
                    agent UNINDEXED,
                    session_id UNINDEXED,
                    source UNINDEXED,
                    tokenize='unicode61 remove_diacritics 2',
                    prefix='2 3'
                );

                CREATE TRIGGER recall_titles_fts_ai AFTER INSERT ON recall_titles BEGIN
                    INSERT INTO title_fts (title, agent, session_id, source)
                        SELECT new.ai_title, new.agent, new.session_id, 'ai' WHERE new.ai_title IS NOT NULL;
                    INSERT INTO title_fts (title, agent, session_id, source)
                        SELECT new.custom_title, new.agent, new.session_id, 'custom' WHERE new.custom_title IS NOT NULL;
                END;
                CREATE TRIGGER recall_titles_fts_au AFTER UPDATE ON recall_titles BEGIN
                    DELETE FROM title_fts
                        WHERE agent = old.agent AND session_id = old.session_id AND source IN ('ai', 'custom');
                    INSERT INTO title_fts (title, agent, session_id, source)
                        SELECT new.ai_title, new.agent, new.session_id, 'ai' WHERE new.ai_title IS NOT NULL;
                    INSERT INTO title_fts (title, agent, session_id, source)
                        SELECT new.custom_title, new.agent, new.session_id, 'custom' WHERE new.custom_title IS NOT NULL;
                END;
                CREATE TRIGGER recall_titles_fts_ad AFTER DELETE ON recall_titles BEGIN
                    DELETE FROM title_fts
                        WHERE agent = old.agent AND session_id = old.session_id AND source IN ('ai', 'custom');
                END;

                CREATE TRIGGER conversation_titles_fts_ai AFTER INSERT ON conversation_titles BEGIN
                    INSERT INTO title_fts (title, agent, session_id, source)
                        VALUES (new.title, new.tool, new.conversation_id, 'picked');
                END;
                CREATE TRIGGER conversation_titles_fts_au AFTER UPDATE ON conversation_titles BEGIN
                    DELETE FROM title_fts
                        WHERE agent = old.tool AND session_id = old.conversation_id AND source = 'picked';
                    INSERT INTO title_fts (title, agent, session_id, source)
                        VALUES (new.title, new.tool, new.conversation_id, 'picked');
                END;
                CREATE TRIGGER conversation_titles_fts_ad AFTER DELETE ON conversation_titles BEGIN
                    DELETE FROM title_fts
                        WHERE agent = old.tool AND session_id = old.conversation_id AND source = 'picked';
                END;

                INSERT INTO title_fts (title, agent, session_id, source)
                    SELECT ai_title, agent, session_id, 'ai' FROM recall_titles WHERE ai_title IS NOT NULL;
                INSERT INTO title_fts (title, agent, session_id, source)
                    SELECT custom_title, agent, session_id, 'custom' FROM recall_titles WHERE custom_title IS NOT NULL;
                INSERT INTO title_fts (title, agent, session_id, source)
                    SELECT title, tool, conversation_id, 'picked' FROM conversation_titles;
                """)
        }

        // Names for sessions with no real title: the first message the user
        // typed, on one line. History rows show it as the headline, so it
        // goes into title_fts too; otherwise searching for a name you saw
        // ranks it as just another message, often outside the top 20. A
        // real title replaces it: inserting into recall_titles deletes the
        // fallback (and, via its trigger, its title_fts row). The indexer
        // fills the table (`VectorStore.fillFallbackTitles`), since picking
        // the "typed" message needs Swift's filter.
        migrator.registerMigration("v20_create_recall_fallback_titles") { db in
            try db.execute(sql: """
                CREATE TABLE recall_fallback_titles (
                    agent TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    PRIMARY KEY (agent, session_id)
                );
                CREATE TRIGGER recall_fallback_titles_fts_ai AFTER INSERT ON recall_fallback_titles BEGIN
                    INSERT INTO title_fts (title, agent, session_id, source)
                        VALUES (new.title, new.agent, new.session_id, 'first');
                END;
                CREATE TRIGGER recall_fallback_titles_fts_au AFTER UPDATE ON recall_fallback_titles BEGIN
                    DELETE FROM title_fts
                        WHERE agent = old.agent AND session_id = old.session_id AND source = 'first';
                    INSERT INTO title_fts (title, agent, session_id, source)
                        VALUES (new.title, new.agent, new.session_id, 'first');
                END;
                CREATE TRIGGER recall_fallback_titles_fts_ad AFTER DELETE ON recall_fallback_titles BEGIN
                    DELETE FROM title_fts
                        WHERE agent = old.agent AND session_id = old.session_id AND source = 'first';
                END;
                CREATE TRIGGER recall_titles_replace_fallback AFTER INSERT ON recall_titles BEGIN
                    DELETE FROM recall_fallback_titles
                        WHERE agent = new.agent AND session_id = new.session_id;
                END;
                """)
        }

        return migrator
    }

    // MARK: - Helpers

    /// Body of migration v17. Internal so tests can run it against rows
    /// written after the migration already ran.
    static let truncateOversizedRecallTextSQL = """
        UPDATE recall_entries
        SET text = substr(text, 1, 100000)
        WHERE length(text) > 100000
        """

    private static let activeStatusFilter =
        Column("status") == SessionStatus.idle.rawValue
        || Column("status") == SessionStatus.working.rawValue
        || Column("status") == SessionStatus.waiting.rawValue

    // MARK: - Session Operations

    /// Find the active session for a given pid+tool. See `activeRow` for how
    /// `conversationId` and `sharedProcess` narrow the match.
    public func findActiveSession(
        pid: Int, tool: SessionTool,
        conversationId: String? = nil, sharedProcess: Bool = false
    ) throws -> Session? {
        try dbPool.read { db in
            try Self.activeRow(
                db, pid: pid, tool: tool,
                conversationId: conversationId, sharedProcess: sharedProcess)
        }
    }

    /// The active row a pid-keyed hook event belongs to: this conversation's
    /// own row, else one with no conversation id yet, else any row for the
    /// pid (the process moved on to a new conversation). The last step is
    /// skipped when the process is shared, because that row belongs to a
    /// different conversation that is still open.
    private static func activeRow(
        _ db: Database, pid: Int, tool: SessionTool,
        conversationId: String?, sharedProcess: Bool
    ) throws -> Session? {
        let rows = try Session
            .filter(Column("pid") == pid)
            .filter(Column("tool") == tool.rawValue)
            .filter(activeStatusFilter)
            .fetchAll(db)
        guard let conversationId else { return rows.first }
        return rows.first { $0.conversationId == conversationId }
            ?? rows.first { $0.conversationId == nil }
            ?? (sharedProcess ? nil : rows.first)
    }

    /// Create a new session. If an active session exists for this pid+tool, end it first,
    /// unless `sharedProcess` says the process runs several conversations at
    /// once (see `CodexAppServer`): then the others are still open.
    @discardableResult
    public func startSession(
        tool: SessionTool, directory: String, pid: Int,
        conversationId: String? = nil,
        hostAppBundleId: String? = nil, hostAppName: String? = nil,
        windowId: String? = nil,
        transcriptPath: String? = nil,
        gitRepoName: String? = nil, gitBranch: String? = nil,
        launchArgs: String? = nil,
        launchDirectory: String? = nil,
        hostWorkspaceFolder: String? = nil,
        sharedProcess: Bool = false
    ) throws -> Session {
        try dbPool.write { db in
            let existing = try Session
                .filter(Column("pid") == pid)
                .filter(Column("tool") == tool.rawValue)
                .filter(Self.activeStatusFilter)
                .order(Column("started_at").desc)
                .fetchAll(db)

            let now = Date()

            // Adopt the active row when it's this same conversation: either
            // one an earlier hook's `updateSession` created before this start
            // landed (no conversation id yet; the Claude desktop app fires
            // SessionStart and UserPromptSubmit in the same second), or this
            // conversation's own row (SessionStart fires again after a
            // compaction). Keep its status and ask; fill in what start knows.
            let adopted: Session? = conversationId.flatMap { conversationId in
                existing.first { $0.conversationId == conversationId }
                    ?? existing.first { $0.conversationId == nil }
            }

            // End every other active session for this pid+tool.
            if !sharedProcess {
                for var session in existing where session.id != adopted?.id {
                    session.status = .completed
                    session.updatedAt = now
                    try session.update(db)
                }
            }

            if var session = adopted {
                session.conversationId = conversationId
                session.directory = directory
                session.launchDirectory = session.launchDirectory ?? launchDirectory ?? directory
                session.hostWorkspaceFolder = session.hostWorkspaceFolder ?? hostWorkspaceFolder
                if session.hostAppBundleId == nil {
                    session.hostAppBundleId = hostAppBundleId
                    session.hostAppName = hostAppName
                }
                session.windowId = windowId ?? session.windowId
                session.transcriptPath = transcriptPath ?? session.transcriptPath
                session.gitRepoName = gitRepoName ?? session.gitRepoName
                session.gitBranch = gitBranch ?? session.gitBranch
                session.launchArgs = session.launchArgs ?? launchArgs
                session.updatedAt = now
                try session.update(db)
                return session
            }

            let session = Session(
                id: UUID().uuidString,
                conversationId: conversationId,
                tool: tool,
                directory: directory,
                launchDirectory: launchDirectory ?? directory,
                hostWorkspaceFolder: hostWorkspaceFolder,
                lastAsk: nil,
                lastReply: nil,
                status: .idle,
                pid: pid,
                hostAppBundleId: hostAppBundleId,
                hostAppName: hostAppName,
                windowId: windowId,
                transcriptPath: transcriptPath,
                gitRepoName: gitRepoName,
                gitBranch: gitBranch,
                launchArgs: launchArgs,
                startedAt: now,
                updatedAt: now,
                lastReadAt: now
            )
            try session.insert(db)
            return session
        }
    }

    /// Update the active session for a pid+tool. Creates one if none exists (idempotent).
    @discardableResult
    public func updateSession(
        pid: Int, tool: SessionTool,
        ask: String? = nil, reply: String? = nil,
        status: SessionStatus? = nil,
        transcriptPath: String? = nil,
        conversationId: String? = nil, directory: String? = nil,
        gitRepoName: String? = nil, gitBranch: String? = nil,
        hostAppBundleId: String? = nil, hostAppName: String? = nil,
        launchArgs: String? = nil,
        sharedProcess: Bool = false
    ) throws -> Session {
        try dbPool.write { db in
            let now = Date()

            if var session = try Self.activeRow(
                db, pid: pid, tool: tool,
                conversationId: conversationId, sharedProcess: sharedProcess)
            {
                if let ask {
                    let truncated = String(ask.prefix(500))
                    session.lastAsk = truncated
                }
                if let reply {
                    let truncated = String(reply.prefix(500))
                    session.lastReply = truncated
                }
                if let status {
                    // Only allow .waiting from .working. PreToolUse sets
                    // working before every tool call, so Notification always
                    // sees working state. A late Notification after Stop
                    // (idle) is stale and must be ignored.
                    let skip = status == .waiting && session.status != .working
                    if !skip {
                        session.status = status
                    }
                }
                if let transcriptPath {
                    session.transcriptPath = transcriptPath
                }
                if let conversationId {
                    session.conversationId = conversationId
                }
                if let directory {
                    session.directory = directory
                }
                if let gitRepoName {
                    session.gitRepoName = gitRepoName
                }
                if let gitBranch {
                    session.gitBranch = gitBranch
                }
                // Fill host-app fields only when empty — first writer wins.
                // A later hook event may supply these when the original
                // lazy-create lacked them; never overwrite a value set by
                // an earlier start/update.
                if let hostAppBundleId, session.hostAppBundleId == nil {
                    session.hostAppBundleId = hostAppBundleId
                }
                if let hostAppName, session.hostAppName == nil {
                    session.hostAppName = hostAppName
                }
                session.launchArgs = session.launchArgs ?? launchArgs
                session.updatedAt = now
                try session.update(db)
                return session
            }

            // No active session — create one
            let session = Session(
                id: UUID().uuidString,
                conversationId: conversationId,
                tool: tool,
                directory: directory ?? FileManager.default.currentDirectoryPath,
                launchDirectory: nil,
                hostWorkspaceFolder: nil,
                lastAsk: ask.map { String($0.prefix(500)) },
                lastReply: reply.map { String($0.prefix(500)) },
                status: status ?? .idle,
                pid: pid,
                hostAppBundleId: hostAppBundleId,
                hostAppName: hostAppName,
                windowId: nil,
                transcriptPath: transcriptPath,
                gitRepoName: gitRepoName,
                gitBranch: gitBranch,
                launchArgs: launchArgs,
                startedAt: now,
                updatedAt: now,
                lastReadAt: now
            )
            try session.insert(db)
            return session
        }
    }

    /// End the active session for a pid+tool.
    public func endSession(pid: Int, tool: SessionTool, status: SessionStatus = .completed) throws {
        try dbPool.write { db in
            if var session = try Session
                .filter(Column("pid") == pid)
                .filter(Column("tool") == tool.rawValue)
                .filter(Self.activeStatusFilter)
                .fetchOne(db)
            {
                session.status = status
                session.updatedAt = Date()
                try session.update(db)
            }
        }
    }

    /// End an active session by row id. For rows with no live process to
    /// fire an end hook — the kill flow uses it when there's nothing to
    /// signal. No-op if the row is already ended.
    public func endSession(id: String, status: SessionStatus = .completed) throws {
        try dbPool.write { db in
            if var session = try Session
                .filter(Column("id") == id)
                .filter(Self.activeStatusFilter)
                .fetchOne(db)
            {
                session.status = status
                session.updatedAt = Date()
                try session.update(db)
            }
        }
    }

    // MARK: - Conversation-ID-Keyed Session Operations
    //
    // These mirror the pid-keyed methods above but match on `conversation_id`
    // instead. Required for tools whose hook subprocess PIDs are not stable
    // across events (e.g. Cursor 1.7+, where each hook is a fresh
    // `/bin/zsh -c` subprocess). The conversation_id is provided by the tool
    // and is stable for the lifetime of a conversation.

    /// Find the active session for a given conversationId+tool.
    public func findActiveSession(conversationId: String, tool: SessionTool) throws -> Session? {
        try dbPool.read { db in
            try Session
                .filter(Column("conversation_id") == conversationId)
                .filter(Column("tool") == tool.rawValue)
                .filter(Self.activeStatusFilter)
                .fetchOne(db)
        }
    }

    /// Create a new session keyed on conversationId+tool. If an active session
    /// exists for this conversationId+tool, end it first. Mirrors the pid-keyed
    /// `startSession`'s "end-then-insert" pattern, but uses conversation_id as
    /// the match key so it never disturbs an unrelated row that happens to
    /// share a PPID (e.g. Cursor 1.7+ hooks fire from fresh `/bin/zsh -c`
    /// subprocesses whose PPIDs can coincide across conversations over a long
    /// Cursor lifetime).
    @discardableResult
    public func startSession(
        conversationId: String,
        tool: SessionTool,
        directory: String,
        hostAppBundleId: String? = nil, hostAppName: String? = nil,
        windowId: String? = nil,
        transcriptPath: String? = nil,
        gitRepoName: String? = nil, gitBranch: String? = nil,
        launchArgs: String? = nil,
        launchDirectory: String? = nil,
        hostWorkspaceFolder: String? = nil
    ) throws -> Session {
        try dbPool.write { db in
            // End any existing active session for this conversationId+tool.
            // Do NOT match on pid — coincident PPIDs across conversations
            // must not collapse two distinct rows.
            let existing = try Session
                .filter(Column("conversation_id") == conversationId)
                .filter(Column("tool") == tool.rawValue)
                .filter(Self.activeStatusFilter)
                .fetchAll(db)

            let now = Date()
            for var session in existing {
                session.status = .completed
                session.updatedAt = now
                try session.update(db)
            }

            let session = Session(
                id: UUID().uuidString,
                conversationId: conversationId,
                tool: tool,
                directory: directory,
                launchDirectory: launchDirectory ?? directory,
                hostWorkspaceFolder: hostWorkspaceFolder,
                lastAsk: nil,
                lastReply: nil,
                status: .idle,
                pid: nil,
                hostAppBundleId: hostAppBundleId,
                hostAppName: hostAppName,
                windowId: windowId,
                transcriptPath: transcriptPath,
                gitRepoName: gitRepoName,
                gitBranch: gitBranch,
                launchArgs: launchArgs,
                startedAt: now,
                updatedAt: now,
                lastReadAt: now
            )
            try session.insert(db)
            return session
        }
    }

    /// Update the active session for a conversationId+tool. Creates one if
    /// none exists (idempotent), with `pid: nil` since callers using this
    /// path don't have a stable PID to record.
    @discardableResult
    public func updateSession(
        conversationId: String, tool: SessionTool,
        ask: String? = nil, reply: String? = nil,
        status: SessionStatus? = nil,
        transcriptPath: String? = nil,
        directory: String? = nil,
        gitRepoName: String? = nil, gitBranch: String? = nil,
        hostAppBundleId: String? = nil, hostAppName: String? = nil
    ) throws -> Session {
        try dbPool.write { db in
            let now = Date()

            if var session = try Session
                .filter(Column("conversation_id") == conversationId)
                .filter(Column("tool") == tool.rawValue)
                .filter(Self.activeStatusFilter)
                .fetchOne(db)
            {
                if let ask {
                    let truncated = String(ask.prefix(500))
                    session.lastAsk = truncated
                }
                if let reply {
                    let truncated = String(reply.prefix(500))
                    session.lastReply = truncated
                }
                if let status {
                    // Only allow .waiting from .working. PreToolUse sets
                    // working before every tool call, so Notification always
                    // sees working state. A late Notification after Stop
                    // (idle) is stale and must be ignored.
                    let skip = status == .waiting && session.status != .working
                    if !skip {
                        session.status = status
                    }
                }
                if let transcriptPath {
                    session.transcriptPath = transcriptPath
                }
                if let directory {
                    session.directory = directory
                }
                if let gitRepoName {
                    session.gitRepoName = gitRepoName
                }
                if let gitBranch {
                    session.gitBranch = gitBranch
                }
                // Fill host-app fields only when empty — first writer wins.
                // The very first event for a missed-sessionStart conversation
                // will lazy-create with these populated; subsequent events
                // re-pass them but won't clobber.
                if let hostAppBundleId, session.hostAppBundleId == nil {
                    session.hostAppBundleId = hostAppBundleId
                }
                if let hostAppName, session.hostAppName == nil {
                    session.hostAppName = hostAppName
                }
                session.updatedAt = now
                try session.update(db)
                return session
            }

            // No active session — lazy-create one. pid stays nil because the
            // caller doesn't have a stable PID for this tool.
            let session = Session(
                id: UUID().uuidString,
                conversationId: conversationId,
                tool: tool,
                directory: directory ?? FileManager.default.currentDirectoryPath,
                launchDirectory: nil,
                hostWorkspaceFolder: nil,
                lastAsk: ask.map { String($0.prefix(500)) },
                lastReply: reply.map { String($0.prefix(500)) },
                status: status ?? .idle,
                pid: nil,
                hostAppBundleId: hostAppBundleId,
                hostAppName: hostAppName,
                windowId: nil,
                transcriptPath: transcriptPath,
                gitRepoName: gitRepoName,
                gitBranch: gitBranch,
                launchArgs: nil,
                startedAt: now,
                updatedAt: now,
                lastReadAt: now
            )
            try session.insert(db)
            return session
        }
    }

    /// End the active session for a conversationId+tool.
    public func endSession(conversationId: String, tool: SessionTool, status: SessionStatus = .completed) throws {
        try dbPool.write { db in
            if var session = try Session
                .filter(Column("conversation_id") == conversationId)
                .filter(Column("tool") == tool.rawValue)
                .filter(Self.activeStatusFilter)
                .fetchOne(db)
            {
                session.status = status
                session.updatedAt = Date()
                try session.update(db)
            }
        }
    }

    /// List sessions ordered by updated_at DESC.
    public func listSessions(
        limit: Int = 20, status: SessionStatus? = nil, tool: SessionTool? = nil
    ) throws -> [Session] {
        try dbPool.read { db in
            var query = Session.order(Column("updated_at").desc)
            if let status {
                query = query.filter(Column("status") == status.rawValue)
            }
            if let tool {
                query = query.filter(Column("tool") == tool.rawValue)
            }
            return try query.limit(limit).fetchAll(db)
        }
    }

    /// List closed sessions, newest first, one row per conversation.
    ///
    /// Backs the `c` closed-sessions view. It is deliberately separate from
    /// `listSessions` for two reasons.
    ///
    /// First, the budget. `listSessions(limit: 50)` is shared by active and
    /// closed rows, so a busy day of live sessions leaves almost no room for
    /// history. The closed view needs its own limit.
    ///
    /// Second, the dedup. Resuming a conversation starts a fresh process, so
    /// the session-start hook inserts a new row while the previous run's row
    /// survives until the 30-day gc sweep. Collapsing here shows each
    /// conversation once without deleting anything.
    ///
    /// A row with no conversation id partitions on its own primary key, so it
    /// always survives — unless `reopenableOnly` is set. That drops rows with
    /// no conversation id (nothing to hand to the agent's resume command)
    /// *before* the limit, so they can't crowd resumable rows out of it.
    ///
    /// A conversation that is running again is excluded outright. Its closed
    /// row describes the previous run of a session the user can already see in
    /// the live list, so offering to reopen it would open a second copy of
    /// something already on screen.
    public func listRecentSessions(limit: Int = 100, reopenableOnly: Bool = false) throws -> [Session] {
        let activeStatuses = [
            SessionStatus.idle.rawValue,
            SessionStatus.working.rawValue,
            SessionStatus.waiting.rawValue,
        ]
        return try dbPool.read { db in
            try Session.fetchAll(db, sql: """
                SELECT * FROM (
                    SELECT *, ROW_NUMBER() OVER (
                        PARTITION BY COALESCE(conversation_id, id), tool
                        ORDER BY updated_at DESC
                    ) AS twin_rank
                    FROM sessions
                    WHERE status NOT IN (?, ?, ?)
                      AND (? = 0 OR COALESCE(conversation_id, '') != '')
                      AND NOT EXISTS (
                          SELECT 1 FROM sessions AS live
                          WHERE live.conversation_id IS NOT NULL
                            AND live.conversation_id = sessions.conversation_id
                            AND live.tool = sessions.tool
                            AND live.status IN (?, ?, ?)
                      )
                )
                WHERE twin_rank = 1
                ORDER BY updated_at DESC
                LIMIT ?
                """, arguments: StatementArguments(
                    activeStatuses + [reopenableOnly] + activeStatuses + [limit]))
        }
    }

    /// Fetch a single session by ID.
    public func getSession(id: String) throws -> Session? {
        try dbPool.read { db in
            try Session.fetchOne(db, key: id)
        }
    }

    // MARK: - Conversation Titles

    /// Store the title the user picked for a conversation, replacing any
    /// earlier pick.
    public func setConversationTitle(conversationId: String, tool: SessionTool, title: String, at date: Date = Date()) throws {
        try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO conversation_titles (conversation_id, tool, title, updated_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(conversation_id, tool) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at
                """,
                arguments: [conversationId, tool.rawValue, title, date.timeIntervalSince1970])
        }
    }

    /// Every picked title, keyed by `ConversationTitleKey`. Small (one row per
    /// conversation the user retitled), so it's read whole on each refresh.
    public func conversationTitles() throws -> [ConversationTitleKey: String] {
        try dbPool.read { db in
            var titles: [ConversationTitleKey: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT conversation_id, tool, title FROM conversation_titles") {
                guard let tool = SessionTool(rawValue: row["tool"]) else { continue }
                titles[ConversationTitleKey(conversationId: row["conversation_id"], tool: tool)] = row["title"]
            }
            return titles
        }
    }

    /// Mark a session as read by setting last_read_at to now.
    public func markSessionRead(id: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE sessions SET last_read_at = ? WHERE id = ?",
                arguments: [Date(), id]
            )
        }
    }

    /// Fast check: mark active sessions with dead PIDs as stale.
    /// Intended to run every poll cycle for responsive cleanup.
    @discardableResult
    public func reapStaleSessions(isProcessAlive: (Int) -> Bool = ProcessLiveness.isAlive) throws -> Int {
        try dbPool.write { db in
            let activeSessions = try Session
                .filter(Self.activeStatusFilter)
                .fetchAll(db)

            var markedStale = 0
            for var session in activeSessions {
                if let pid = session.pid, !isProcessAlive(pid) {
                    session.status = .stale
                    session.updatedAt = Date()
                    try session.update(db)
                    markedStale += 1
                }
            }
            return markedStale
        }
    }

    /// Garbage collect: delete old completed sessions and mark stale ones.
    /// Returns (deleted, marked_stale) counts.
    @discardableResult
    public func gc(olderThan: TimeInterval = 30 * 24 * 3600, isProcessAlive: (Int) -> Bool = ProcessLiveness.isAlive) throws -> (deleted: Int, markedStale: Int) {
        try dbPool.write { db in
            let cutoff = Date().addingTimeInterval(-olderThan)

            // Delete old completed/canceled/stale sessions
            let deleted = try Session
                .filter(Column("status") == SessionStatus.completed.rawValue
                    || Column("status") == SessionStatus.canceled.rawValue
                    || Column("status") == SessionStatus.stale.rawValue)
                .filter(Column("updated_at") < cutoff)
                .deleteAll(db)

            // Mark stale: active sessions whose PID is dead
            let activeSessions = try Session
                .filter(Self.activeStatusFilter)
                .fetchAll(db)

            var markedStale = 0
            for var session in activeSessions {
                if let pid = session.pid, !isProcessAlive(pid) {
                    session.status = .stale
                    session.updatedAt = Date()
                    try session.update(db)
                    markedStale += 1
                }
            }

            return (deleted: deleted, markedStale: markedStale)
        }
    }

    // MARK: - Remote Claude Code Session Operations

    /// Replace-all semantics for remote Claude Code sessions.
    ///
    /// In a single write transaction: (1) delete rows whose id is NOT in the
    /// input set, then (2) upsert every input session. This mirrors the
    /// server's view — archived/deleted cloud sessions disappear locally on
    /// the next refresh.
    public func upsertRemoteClaudeCodeSessions(_ sessions: [RemoteClaudeCodeSession]) throws {
        try dbPool.write { db in
            let ids = sessions.map(\.id)
            if ids.isEmpty {
                try db.execute(sql: "DELETE FROM remote_claude_code_sessions")
            } else {
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                try db.execute(
                    sql: "DELETE FROM remote_claude_code_sessions WHERE id NOT IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
            }
            for session in sessions {
                try session.save(db)
            }
        }
    }

    /// Mark a remote Claude Code session as read by stamping last_read_at. The
    /// row's API-reported `unread` flag is left untouched; `RemoteClaudeCodeSession.isUnread`
    /// combines both (a locally-marked read wins until a newer `last_event_at`
    /// arrives).
    public func markRemoteClaudeCodeSessionRead(id: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE remote_claude_code_sessions SET last_read_at = ? WHERE id = ?",
                arguments: [Date(), id]
            )
        }
    }

    /// List all remote Claude Code sessions ordered by last_event_at DESC.
    public func listRemoteClaudeCodeSessions() throws -> [RemoteClaudeCodeSession] {
        try dbPool.read { db in
            try RemoteClaudeCodeSession
                .order(Column("last_event_at").desc)
                .fetchAll(db)
        }
    }

    /// Delete all cached remote Claude Code sessions. Used by Disconnect.
    public func clearRemoteClaudeCodeSessions() throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM remote_claude_code_sessions")
        }
    }
}

/// Identifies a conversation across the session rows its resumes create.
public struct ConversationTitleKey: Hashable, Sendable {
    public let conversationId: String
    public let tool: SessionTool

    public init(conversationId: String, tool: SessionTool) {
        self.conversationId = conversationId
        self.tool = tool
    }
}
