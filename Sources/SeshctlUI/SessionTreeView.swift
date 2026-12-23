import SwiftUI
import SeshctlCore

struct SessionTreeView: View {
    @ObservedObject var viewModel: SessionListViewModel
    @ObservedObject var connectionStore: ClaudeCodeConnectionStore
    @StateObject private var hostAppResolver = HostAppResolver()
    @AppStorage(AppearanceDefaults.rowLayoutKey) private var rowLayout: RowLayout = AppearanceDefaults.rowLayoutDefault
    /// Opens the selected row, exactly as Enter does. See `SessionListView`.
    var onOpenSelected: (() -> Void)?
    var onOpenDetail: ((Session) -> Void)?
    /// Handler for opening a bridged local row's claude.ai twin. See the
    /// matching property on `SessionListView`.
    var onOpenWeb: ((Session) -> Void)?

    init(
        viewModel: SessionListViewModel,
        connectionStore: ClaudeCodeConnectionStore,
        onOpenSelected: (() -> Void)? = nil,
        onOpenDetail: ((Session) -> Void)? = nil,
        onOpenWeb: ((Session) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.connectionStore = connectionStore
        self.onOpenSelected = onOpenSelected
        self.onOpenDetail = onOpenDetail
        self.onOpenWeb = onOpenWeb
    }

    var body: some View {
        let ordered = viewModel.treeOrderedRows
        // Compute once per body pass — `hasMultipleAgentTypes` walks
        // `orderedRows`; lifting it out of the per-row ViewBuilder
        // avoids O(rows) walks per layout.
        let showAgentBadge = AgentBadgeSpec.isShown && viewModel.hasMultipleAgentTypes

        ScrollViewReader { proxy in
            ScrollView {
                // LazyVStack intentional — tree mode doesn't animate reorders
                // (the row-rearrange animation is opt-in on the time-sorted
                // list view in `SessionListView`). Row identity is stable
                // across status changes for free since the `rowViewIdentity`
                // refactor.
                LazyVStack(spacing: 4) {
                    ForEach(viewModel.treeGroups) { group in
                        GroupHeaderView(name: group.name, count: group.rows.count, isRepo: group.isRepo)
                            .id(group.id)

                        ForEach(group.rows, id: \.id) { row in
                            let index = ordered.firstIndex(where: { $0.id == row.id }) ?? -1
                            let isSelected = index >= 0 && index == viewModel.selectedIndex
                            let isActive = row.isActive

                            rowView(for: row, showAgentBadge: showAgentBadge, isSelected: isSelected)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if viewModel.clickRow(id: row.id, layout: rowLayout) == .open {
                                        onOpenSelected?()
                                    }
                                }
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(isSelected
                                            ? Color.accentColor.opacity(0.2)
                                            : Color.clear)
                                )
                                .opacity(isActive || isSelected ? 1.0 : 0.7)
                                .id(rowViewIdentity(for: row))
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .followSelectionScroll(
                ordered: ordered,
                selectedIndex: viewModel.selectedIndex,
                proxy: proxy
            )
        }
    }

    /// Renders a tree-view row for a `DisplayRow`. Local rows use
    /// `SessionRowView`; remote rows use `RemoteClaudeCodeRowView`.
    /// `showAgentBadge` is computed once at the parent body — see the
    /// note in `body` — and passed down so this builder doesn't re-walk
    /// `orderedRows` per row.
    @ViewBuilder
    private func rowView(for row: DisplayRow, showAgentBadge: Bool, isSelected: Bool) -> some View {
        switch row {
        case .local(let session):
            SessionRowView(
                session: session,
                hostApp: hostAppResolver.resolve(session: session),
                isUnread: viewModel.unreadSessionIds.contains(session.id),
                isBridged: viewModel.bridgedLocalIds.contains(session.id),
                showCloudAffordances: connectionStore.hasClaudeConnection,
                showAgentBadge: showAgentBadge,
                awaySummary: viewModel.awaySummariesById[session.id] ?? viewModel.latestAssistantById[session.id],
                title: viewModel.titlesById[session.id],
                isSelected: isSelected,
                modelPill: viewModel.modelPill(for: session),
                titleSuggestion: viewModel.titleSuggestionsById[session.id],
                // Tree view has no time-based section headers, so the age
                // slot does the day-context work itself via relative-day
                // shorthand ("1d") for yesterday.
                yesterdayStyle: .relativeDay,
                onDetail: onOpenDetail.map { handler in
                    {
                        viewModel.markSessionRead(session)
                        handler(session)
                    }
                },
                // Only bridged rows get a live handler — an unbridged local has
                // no web twin, and the glyph isn't rendered for it anyway.
                onOpenWeb: viewModel.bridgedLocalIds.contains(session.id)
                    ? onOpenWeb.map { handler in { handler(session) } }
                    : nil
            )
        case .remoteCodex(let thread):
            RemoteSessionRow(
                thread: thread, yesterdayStyle: .relativeDay,
                isSelected: isSelected, hostApp: hostAppResolver.codexDesktopApp(),
                showAgentBadge: showAgentBadge
            )
        case .remote(let remote):
            RemoteClaudeCodeRowView(
                session: remote,
                isSelected: isSelected,
                isUnread: viewModel.unreadSessionIds.contains(remote.id),
                isStale: connectionStore.state == .authExpired,
                hostApp: hostAppResolver.claudeDesktopApp(),
                showAgentBadge: showAgentBadge,
                awaySummary: connectionStore.remoteAwaySummariesById[remote.id],
                modelPill: viewModel.modelPill(for: remote),
                yesterdayStyle: .relativeDay
            )
        }
    }
}

private struct GroupHeaderView: View {
    let name: String
    let count: Int
    let isRepo: Bool

    @AppStorage(AppearanceDefaults.repoAccentBarKey) private var repoAccentBarEnabled: Bool = AppearanceDefaults.repoAccentBarDefault

    var body: some View {
        HStack(spacing: 6) {
            RepoChip(text: name, color: chipColor, size: .header)
            Text("\(count)")
                .font(.system(size: RepoChip.Size.header.fontSize, weight: .medium))
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    /// Chip color for the group header: the repo accent, or gray when
    ///   - the toggle is off (matching the rows' gray chip), or
    ///   - the group is a synthetic non-repo bucket (e.g. "Cloud — no
    ///     repo") where a confident repo color would be misleading.
    private var chipColor: Color {
        guard repoAccentBarEnabled, isRepo, let color = repoAccentColor(for: name) else { return .secondary }
        return color
    }
}
