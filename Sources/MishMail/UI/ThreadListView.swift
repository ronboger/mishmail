import Combine
import SwiftUI

enum GroupBy: String, CaseIterable {
    case date, starred, important, sender, label, unread, aiCategory

    var title: String {
        switch self {
        case .date: return "Date"
        case .starred: return "Starred"
        case .important: return "Important"
        case .sender: return "Email or domain"
        case .label: return "Labels"
        case .unread: return "Unread"
        case .aiCategory: return "AI category"
        }
    }

    var icon: String {
        switch self {
        case .date: return "calendar"
        case .starred: return "star"
        case .important: return "exclamationmark.circle"
        case .sender: return "at"
        case .label: return "tag"
        case .unread: return "envelope.badge"
        case .aiCategory: return "sparkles"
        }
    }
}

struct ThreadListView: View {
    @Environment(MailStore.self) var store
    // Deliberately no `ListFocusState` here. `ObservableObject` invalidation
    // is per object, so observing it re-ran this whole body on every ↓ / j:
    // every row model, every context menu, and a dozen `onChange` equality
    // checks (including the full `[MailThread]`). Focus is read only by
    // `ThreadSelectionList` (the List's selection binding) and by one
    // `FocusedThreadRow` per row.
    @AppStorage("groupBy") private var groupByRaw = GroupBy.date.rawValue
    @AppStorage("fontScale") private var fontScale = 1.0
    @AppStorage("priorityMode") private var priorityModeRaw = PrioritySplit.Mode.starred.rawValue
    @AppStorage("vipAlwaysPins") private var vipAlwaysPins = true
    /// 0 = all starred; default 7 = only pin threads from the last week.
    @AppStorage("priorityWindowDays") private var priorityWindowDays = 7
    /// Limit of the Starred section; 0 = no limit. Default 10.
    @AppStorage("priorityMaxCount") private var priorityMaxCount = 10
    /// Limit of the VIP section; 0 = no limit. Default 5.
    @AppStorage("vipMaxCount") private var vipMaxCount = 5
    /// "Show more" in the VIP header.
    @State private var showsAllVIPs = false

    private var prioritySettings: PrioritySplit.Settings {
        .init(mode: PrioritySplit.Mode(rawValue: priorityModeRaw) ?? .starred,
              vipAlwaysPins: vipAlwaysPins, windowDays: priorityWindowDays,
              maxCount: priorityMaxCount,
              vipMaxCount: showsAllVIPs ? 0 : vipMaxCount)
    }

    private var groupBy: GroupBy { GroupBy(rawValue: groupByRaw) ?? .date }

    private var groupedThreadCount: Int {
        grouped.reduce(0) { $0 + $1.threads.count }
    }

    /// Compared with the view's opening chips (which include a saved
    /// category pick), not the bare defaults, so a saved pick is not a filter.
    private var filtersAreActive: Bool {
        store.chips != FilterChips.initial(for: store.selectedView)
    }

    /// Only the very first sync shows a spinner. Background passes run every
    /// minute and must not flicker an empty Trash or hide search actions.
    private var isFirstSyncRunning: Bool {
        !store.syncStatus.isEmpty && store.accounts.contains { $0.historyId == nil }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !store.committedSearch.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView {
                Label("No local matches", systemImage: "magnifyingglass")
            } description: {
                Text("Nothing cached matches “\(store.committedSearch)”. Older mail may still be on Gmail.")
            } actions: {
                Button { store.searchAllGmail() } label: {
                    Label(store.serverSearching ? "Searching…" : "Search all of Gmail",
                          systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.serverSearching)
            }
        } else if filtersAreActive {
            ContentUnavailableView {
                Label("No conversations match these filters", systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button("Clear filters") { store.resetChips() }
                .buttonStyle(.borderedProminent)
            }
        } else if store.accounts.isEmpty {
            ContentUnavailableView(
                "No accounts connected",
                systemImage: "person.crop.circle.badge.plus",
                description: Text("Add a Google account from the account menu to get started.")
            )
        } else if isFirstSyncRunning {
            VStack(spacing: 10) {
                ProgressView()
                Text("Syncing \(store.selectedView.title)…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        } else {
            let title = emptyViewTitle
            ContentUnavailableView(
                title.0,
                systemImage: title.1,
                description: Text(title.2)
            )
        }
    }

    private var emptyViewTitle: (String, String, String) {
        switch store.selectedView {
        case .spam:
            return ("No spam", "exclamationmark.octagon", "Gmail deletes spam after 30 days.")
        case .trash:
            return ("Trash is empty", "trash", "Deleted conversations will appear here.")
        case .sent:
            return ("No sent conversations", "paperplane", "Messages you send will appear here.")
        case .drafts:
            return ("No drafts", "doc", "Unsent messages will appear here.")
        case .starred:
            return ("No starred conversations", "star", "Star a conversation to keep it here.")
        case .snoozed:
            return ("Nothing snoozed", "clock", "Snoozed conversations will return here later.")
        default:
            return ("Nothing in \(store.selectedView.title)", "tray", "You're all caught up.")
        }
    }

    /// Cached grouping — rebuilt only when inputs change, not every body pass.
    @State private var grouped: [ThreadListSection] = []
    @State private var flatDisplayOrder: [String] = []
    /// Per-thread display strings and sorted label chips, cached alongside
    /// `grouped`. Their inputs (thread fields, labelsByAccount) are already
    /// recompute triggers, and building them in the row — HTML-entity
    /// decoding, hex color parsing, date formatting for VoiceOver — redid
    /// that work on every row body pass.
    @State private var rowDisplay: [String: ThreadRowDisplay] = [:]
    /// What `rowDisplay` was built from, so a pass that changes one thread
    /// reuses the strings of the others.
    @State private var rowDisplaySource = RowDisplaySource()

    private struct RowDisplaySource {
        var threads: [String: MailThread] = [:]
        var labelsByAccount: [String: [LabelRow]] = [:]
        var accountTags: [String: String] = [:]
        /// The VoiceOver label words the date relative to today.
        var day: DateComponents?
    }
    /// Bumped by every layout pass. `ThreadListSections` compares this
    /// instead of the (non-Equatable) grouped tuples to decide whether its
    /// body must re-run.
    @State private var layoutGeneration = 0

    /// Labels view: sections the user folded shut. Keyboard nav skips them.
    @State private var collapsedLabels: Set<String> = []

    private func isCollapsed(_ title: String) -> Bool {
        store.selectedView == .labels && collapsedLabels.contains(title)
    }

    /// Everything `recomputeLayout` (and `groups()`) reads, as one value.
    /// One `onChange` over this replaces a dozen separate ones: a reload that
    /// swaps `threads` and `vipThreadIds` in the same transaction used to
    /// fire two full layout passes. Array/Set/Dictionary `==` short-circuits
    /// on shared storage, so the unchanged comparison stays cheap.
    private struct LayoutInputs: Equatable {
        var threads: [MailThread]
        var vipThreadIds: Set<String>
        var selectedView: MailboxView
        var groupByRaw: String
        var priority: PrioritySplit.Settings
        var collapsedLabels: Set<String>
        // groups() reads these — without them the cached sections go stale
        // (aiCategory grouping, Labels view after rename/reorder).
        var aiCategories: [String: String]
        var labelsByAccount: [String: [LabelRow]]
        var suppressedDraftThreadIds: Set<String>
        // Hidden-category set feeds Priority hoist suppression — recompute
        // even when threads identity is unchanged (star pin-through).
        var effectiveCategoryHide: Set<String>
        // labelSections orders its sections by the accounts list, and the
        // account tags on the rows come from it.
        var accounts: [Account]
        var activeAccountId: String?
    }

    private var layoutInputs: LayoutInputs {
        LayoutInputs(
            threads: store.threads,
            vipThreadIds: store.vipThreadIds,
            selectedView: store.selectedView,
            groupByRaw: groupByRaw,
            priority: prioritySettings,
            collapsedLabels: collapsedLabels,
            aiCategories: store.aiCategories,
            labelsByAccount: store.labelsByAccount,
            suppressedDraftThreadIds: store.suppressedDraftThreadIds,
            effectiveCategoryHide: store.effectiveCategoryHide,
            accounts: store.accounts,
            activeAccountId: store.activeAccountId)
    }

    /// Account id → tag for the rows. Empty unless the list can mix accounts.
    private var accountTags: [String: String] {
        guard store.activeAccountId == nil else { return [:] }
        switch store.selectedView {
        case .account, .label: return [:]
        case .saved(let id, _):
            if store.savedViews.first(where: { $0.id == id })?.accountId != nil { return [:] }
        default: break
        }
        return AccountTags.titles(for: store.accounts.map {
            .init(id: $0.id, displayName: $0.displayName, senderName: $0.senderName)
        })
    }

    /// Rebuild Priority + group sections and keyboard `displayOrder`.
    /// When `scrollProxy` is provided, consume a pending star-scroll hold and
    /// restore the viewport so starring into Priority does not jump the list.
    private func recomputeLayout(scrollProxy: ScrollViewProxy? = nil) {
        PerfMetrics.measure(.listGroup, meta: "n=\(store.threads.count)") {
            let visibleThreads = store.selectedView == .drafts
                ? store.threads.filter { !store.suppressedDraftThreadIds.contains($0.id) }
                : store.threads
            var display: [String: ThreadRowDisplay] = [:]
            display.reserveCapacity(visibleThreads.count)
            var source = RowDisplaySource(
                labelsByAccount: store.labelsByAccount,
                accountTags: accountTags,
                day: Calendar.current.dateComponents(
                    [.year, .month, .day, .timeZone], from: Date()))
            source.threads.reserveCapacity(visibleThreads.count)
            let reusable = source.day == rowDisplaySource.day
                && source.labelsByAccount == rowDisplaySource.labelsByAccount
                && source.accountTags == rowDisplaySource.accountTags
            for thread in visibleThreads {
                source.threads[thread.id] = thread
                if reusable, let built = rowDisplay[thread.id],
                   rowDisplaySource.threads[thread.id] == thread {
                    display[thread.id] = built
                    continue
                }
                let rowChips = thread.labels
                    .compactMap { store.labelChip($0, account: thread.accountId) }
                    .sorted { $0.name < $1.name }
                display[thread.id] = ThreadRowDisplay(
                    thread: thread, labels: rowChips,
                    accountTag: source.accountTags[thread.accountId])
            }
            rowDisplay = display
            rowDisplaySource = source
            var settings = prioritySettings
            if store.selectedView != .inbox { settings.mode = .off }
            let split = PrioritySplit.sections(
                visibleThreads, settings: settings,
                vipThreadIds: store.vipThreadIds,
                hiddenCategories: store.effectiveCategoryHide,
                newerThan: settings.newerThan)
            var out: [ThreadListSection] = []
            if !split.starred.isEmpty {
                out.append(.init(kind: .starred, title: settings.mode == .starredImportant
                                    ? "Starred and Important" : "Starred",
                                 threads: split.starred))
            }
            if !split.vip.isEmpty {
                let foldable = showsAllVIPs && vipMaxCount > 0 && split.vip.count > vipMaxCount
                out.append(.init(kind: .vip(hidden: split.vipOverflow, foldable: foldable),
                                 title: "VIP", threads: split.vip))
            }
            let hasPins = !out.isEmpty
            for (index, group) in groups(split.rest).enumerated() {
                out.append(.init(kind: .group(afterPins: hasPins && index == 0),
                                 title: group.0, threads: group.1))
            }
            grouped = out
            layoutGeneration &+= 1
            flatDisplayOrder = out.flatMap { isCollapsed($0.title) ? [] : $0.threads.map(\.id) }
            // prioritySectionIds drives unstar auto-advance within the section.
            // Both write-backs below are no-ops when nothing changed, so a
            // layout pass can't republish the store and loop back here.
            store.updateDisplayOrder(flatDisplayOrder,
                                     prioritySectionIds: split.starred.map(\.id))
            // Superhuman-style: land with the top row already selected
            // (highlight only — never opens) so ↩ opens it right away.
            store.autoSelectTopThread()

            // Star-into-Priority: NSTableView scrolls the selected row into
            // view after its position jumps to the Priority section. Counter
            // that one-shot by scrolling the pre-star neighbor back into place
            // with animations disabled (no second animated jump).
            if let proxy = scrollProxy,
               let holdId = store.consumeStarScrollHold() {
                let selectedId = store.selectedThreadId
                let priorityIds = Set(split.starred.map(\.id))
                if StarNavAnchor.shouldRestoreScrollHold(
                    holdId: holdId,
                    selectedId: selectedId,
                    holdPresentInOrder: flatDisplayOrder.contains(holdId),
                    selectedInPriority: selectedId.map { priorityIds.contains($0) } ?? false
                ) {
                    // After the layout pass so the hold row's identity exists.
                    DispatchQueue.main.async {
                        var t = Transaction()
                        t.disablesAnimations = true
                        withTransaction(t) {
                            proxy.scrollTo(holdId, anchor: nil)
                        }
                    }
                }
            }
        }
    }

    private func groups(_ threads: [MailThread]) -> [(String, [MailThread])] {
        // The Labels view always groups by label (that's the whole point),
        // regardless of the user's grouping preference.
        if store.selectedView == .labels { return labelSections(threads) }
        switch groupBy {
        case .date: return groupedByDate(threads)
        case .starred: return partition(threads, "Starred", "Everything else") { $0.isStarred }
        case .important: return partition(threads, "Important", "Everything else") { $0.labels.contains("IMPORTANT") }
        case .unread: return partition(threads, "Unread", "Read") { $0.isUnread }
        case .sender: return groupedBy(threads) { $0.fromDisplay }
        case .label: return groupedBy(threads) { thread in
            let userLabel = thread.labels
                .compactMap { store.labelName($0, account: thread.accountId) }
                .sorted().first
            return userLabel ?? "No label"
        }
        case .aiCategory: return groupedBy(threads) { store.aiCategories[$0.id] ?? "Unsorted" }
        }
    }

    /// Notion Mail-style Labels view: one section per user label, in the
    /// organizer's label order; a thread files under its first label in
    /// that order (each thread appears once so keyboard nav stays sane).
    private func labelSections(_ threads: [MailThread]) -> [(String, [MailThread])] {
        var orderedNames: [String] = []
        var seen = Set<String>()
        for account in store.accounts {
            for label in store.userLabels(forAccount: account.id)
            where seen.insert(label.name).inserted {
                orderedNames.append(label.name)
            }
        }
        let rank = Dictionary(orderedNames.enumerated().map { ($1, $0) },
                              uniquingKeysWith: { first, _ in first })
        var buckets: [String: [MailThread]] = [:]
        for thread in threads {
            let name = thread.labels
                .compactMap { store.labelName($0, account: thread.accountId) }
                .min { (rank[$0] ?? .max) < (rank[$1] ?? .max) }
            buckets[name ?? "No label", default: []].append(thread)
        }
        var out = orderedNames.compactMap { name in buckets[name].map { (name, $0) } }
        if let rest = buckets["No label"] { out.append(("No label", rest)) }
        return out
    }

    private func groupedByDate(_ threads: [MailThread]) -> [(String, [MailThread])] {
        // Bucket by the same activity date the list is ordered on. Inbox-style
        // views use lastInboundDate so replying does not re-hoist a thread
        // into the "Today" section (SQL inbound sort alone only orders
        // *within* buckets).
        let inbound = MailStore.usesInboundSort(for: store.selectedView)
        return ThreadDateSections.group(threads) {
            ThreadListPaging.activityDate(of: $0, inboundSort: inbound)
        }
    }

    private func partition(_ threads: [MailThread], _ yes: String, _ no: String,
                           test: (MailThread) -> Bool) -> [(String, [MailThread])] {
        let hits = threads.filter(test)
        let misses = threads.filter { !test($0) }
        var out: [(String, [MailThread])] = []
        if !hits.isEmpty { out.append((yes, hits)) }
        if !misses.isEmpty { out.append((no, misses)) }
        return out
    }

    private func groupedBy(_ threads: [MailThread],
                           _ key: (MailThread) -> String) -> [(String, [MailThread])] {
        let buckets = Dictionary(grouping: threads, by: key)
        return buckets
            .sorted { ($0.value.first?.lastDate ?? .distantPast) > ($1.value.first?.lastDate ?? .distantPast) }
            .map { ($0.key, $0.value) }
    }

    var body: some View {
        VStack(spacing: 0) {
            SignInWarningBar()
            // Notion Mail-style: while a search is committed, a banner above
            // the filter bar makes it unmistakable that the list is filtered.
            if !store.committedSearch.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11)).foregroundStyle(Color.notionAccent)
                    Text("Results for")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Text("\u{201C}\(store.committedSearch)\u{201D}")
                        .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text("· \(store.threads.count)")
                        .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        store.clearSearch()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 11))
                            Text("Clear").font(.system(size: 11.5))
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Back to \(store.selectedView.title) (Esc)")
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.notionAccent.opacity(0.08))
                Divider()
            }
            FilterBar()
            Divider()
            SearchHintBar()
            if !store.checkedThreadIds.isEmpty {
                multiSelectBar
                Divider()
            }
            // ScrollViewReader counters the star-into-Priority scroll jump
            // (NSTableView keeps the selected row visible after re-partition).
            ScrollViewReader { proxy in
            ThreadSelectionList(
                onSelect: { store.selectFromList($0) }
            ) {
                ThreadListSections(
                    grouped: grouped,
                    rowDisplay: rowDisplay,
                    layoutGeneration: layoutGeneration,
                    collapsedLabels: collapsedLabels,
                    onToggleCollapsed: { title in
                        withAnimation(PMMotion.feedback) {
                            if collapsedLabels.contains(title) { collapsedLabels.remove(title) }
                            else { collapsedLabels.insert(title) }
                        }
                    },
                    onToggleVIPs: { showsAllVIPs.toggle() }
                )
            }
            .onAppear { recomputeLayout(scrollProxy: proxy) }
            // Every layout input in one comparison — see `LayoutInputs`.
            .onChange(of: layoutInputs) { recomputeLayout(scrollProxy: proxy) }
            // Date buckets ("Today"/"Yesterday") and the Priority recency
            // cutoff capture "now" at recompute time — refresh at midnight
            // (and on time-zone changes) so they don't go stale overnight.
            // The notification can arrive off-main; @State needs main.
            .onReceive(NotificationCenter.default
                .publisher(for: .NSCalendarDayChanged)
                .receive(on: RunLoop.main)) { _ in
                recomputeLayout(scrollProxy: proxy)
            }
            } // ScrollViewReader
        }
        .background(Color.notionContent)
        .navigationTitle(store.selectedView.title)
        .toolbar {
            // Notion-style view glyph next to the title. Shared glass is
            // hidden so it stays a bare colored icon — no capsule, no
            // scroll-edge flicker with the detail nav trio.
            ToolbarItem(placement: .navigation) {
                Image(systemName: store.selectedView.icon)
                    .foregroundStyle(store.selectedView.iconColor)
            }
            .pmHideSharedBackground()
            // While searching, let the user reach past the local cache to Gmail.
            if !store.committedSearch.trimmingCharacters(in: .whitespaces).isEmpty {
                ToolbarItem(placement: .automatic) {
                    Button { store.searchAllGmail() } label: {
                        Label(store.serverSearching ? "Searching…" : "Search all of Gmail",
                              systemImage: "magnifyingglass.circle")
                    }
                    .disabled(store.serverSearching)
                    .help("Pull matching messages from Gmail, beyond the local cache")
                }
            }
        }
        .overlay {
            if groupedThreadCount == 0 {
                emptyState
            }
        }
        // Undo toast and notice toast (both bottom-leading) live in ContentView.
    }

    /// Compact bulk-action strip when one or more checkboxes are on.
    private var multiSelectBar: some View {
        HStack(spacing: 10) {
            Text("\(store.checkedThreadIds.count) selected")
                .font(.system(size: 12 * fontScale, weight: .semibold))
                .monospacedDigit()
            Text("esc to clear")
                .font(.system(size: 11 * fontScale))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Archive") { store.archiveChecked() }
                .buttonStyle(.borderless)
                .help("Archive selected (\(store.keyBindings.key(for: .archive)))")
            Button("Trash", role: .destructive) { store.trashChecked() }
                .buttonStyle(.borderless)
                .help("Trash selected (\(store.keyBindings.key(for: .trash)))")
            Button("Star") { store.toggleStarChecked() }
                .buttonStyle(.borderless)
            Button("Read/Unread") { store.toggleReadChecked() }
                .buttonStyle(.borderless)
            Button("Label") { store.perform(.label) }
                .buttonStyle(.borderless)
                .help("Label selected (\(store.keyBindings.key(for: .label)))")
            Button {
                store.clearCheckedThreads()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Clear selection (Esc)")
            .accessibilityLabel("Clear selection")
        }
        .font(.system(size: 12 * fontScale))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.notionAccent.opacity(0.08))
    }
}

/// The thread `List` plus its selection binding — the only list-level view
/// that observes `ListFocusState`. A ↓ / j re-runs just this body: the List
/// gets the new selection (NSTableView highlight + scroll-into-view), and
/// `content` is a value built by `ThreadListView`, so its Equatable
/// sections skip their body entirely. Per-row focus flows through
/// `FocusedThreadRow`.
///
/// Do NOT wrap `content` in `.equatable()`. The wrapper hides the tagged
/// rows from `List(selection:)`: clicks stop selecting and the highlight
/// never moves (shipped once, reverted in 9074323). SwiftUI already uses
/// `ThreadListSections`' own `==` because the view is not plain data —
/// verified in the demo build: three ↓ presses re-ran this body three
/// times and `ThreadListSections` / `ThreadListView` bodies zero times.
private struct ThreadSelectionList<Content: View>: View {
    @EnvironmentObject private var listFocus: ListFocusState
    @AppStorage("fontScale") private var fontScale = 1.0
    let onSelect: (String?) -> Void
    let content: Content

    init(onSelect: @escaping (String?) -> Void,
         @ViewBuilder content: () -> Content) {
        self.onSelect = onSelect
        self.content = content()
    }

    var body: some View {
        List(selection: Binding(get: { listFocus.id }, set: onSelect)) {
            content
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // The table counts an unmeasured row at this height. The default (24)
        // is far from a real row, and the list jumped by the difference each
        // time rows off screen were measured again.
        .environment(\.defaultMinListRowHeight, 30 * fontScale + 8)
        // No `.contentMargins(.top, …)`: SwiftUI writes it to the scroll
        // view's `contentInsets`, AppKit's titlebar pass resets those to zero,
        // and a list at its top jumped down and back on every update.
    }
}

/// One section of the list.
struct ThreadListSection: Identifiable {
    enum Kind: Equatable {
        case starred
        /// `hidden`: VIP threads over the limit. `foldable`: "Show more" is on.
        case vip(hidden: Int, foldable: Bool)
        /// `afterPins`: the first group below the pinned sections.
        case group(afterPins: Bool)
    }
    let kind: Kind
    let title: String
    let threads: [MailThread]

    /// Not the title alone: grouping by Starred also makes a "Starred" group.
    var id: String {
        switch kind {
        case .starred: return "pin.starred"
        case .vip: return "pin.vip"
        case .group: return "group." + title
        }
    }

    var isPinned: Bool {
        if case .group = kind { return false }
        return true
    }
}

/// Count and link in the Starred header while more mail is starred than the
/// section holds (the limit, the recency window, archived stars). Its own
/// view so a sidebar count change does not rebuild the rows.
private struct StarredHeaderCount: View {
    @Environment(MailStore.self) private var store
    let shownCount: Int

    var body: some View {
        let total = store.unreadCounts["starred"] ?? 0
        if shownCount > 0, total > shownCount {
            Text("\(shownCount) of \(total)")
                .fontWeight(.regular).monospacedDigit()
            Spacer(minLength: 8)
            Button("See all") { store.goTo(.starred) }
                .buttonStyle(.plain)
                .foregroundStyle(Color.notionAccent)
                .help("\(shownCount) of \(total) starred conversations are here. Open Starred to see them all.")
                .accessibilityLabel("See all \(total) starred conversations")
                .accessibilityIdentifier("allStarredLink")
        }
    }
}

/// Section headers, rows, and the load-older footer. Equatable (by
/// conformance only — see `ThreadSelectionList`) on the
/// layout generation (plus the collapsed set its headers draw), so a focus
/// move — which re-runs `ThreadSelectionList` — never re-runs this body.
/// Store properties read here (paging flags, the open mailbox) are tracked by
/// Observation on this view directly, so they still invalidate it without
/// going through `==`.
private struct ThreadListSections: View, Equatable {
    @Environment(MailStore.self) private var store
    @AppStorage("fontScale") private var fontScale = 1.0
    let grouped: [ThreadListSection]
    let rowDisplay: [String: ThreadRowDisplay]
    let layoutGeneration: Int
    let collapsedLabels: Set<String>
    let onToggleCollapsed: (String) -> Void
    let onToggleVIPs: () -> Void

    // `grouped` and `rowDisplay` only change inside a layout pass, which
    // bumps `layoutGeneration`. The closure mutates the parent's @State
    // (reference-backed), so a kept old copy stays correct.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.layoutGeneration == rhs.layoutGeneration
            && lhs.collapsedLabels == rhs.collapsedLabels
    }

    private func isCollapsed(_ title: String) -> Bool {
        store.selectedView == .labels && collapsedLabels.contains(title)
    }

    var body: some View {
        ForEach(grouped) { section in
            if section.kind == .group(afterPins: true) { restDivider }
            Section {
                if !isCollapsed(section.title) {
                ForEach(section.threads) { thread in
                    ThreadListRow(
                        thread: thread,
                        display: rowDisplay[thread.id]
                            ?? ThreadRowDisplay(thread: thread, labels: []))
                        .tag(thread.id)
                        .id(thread.id)
                }
                }
            } header: {
                // Compact so the pinned (sticky) header stays a thin
                // line while scrolling. Secondary gray adapts to the
                // theme and sets headers clearly apart from thread text.
                if store.selectedView == .labels {
                    labelSectionHeader(section.title, count: section.threads.count)
                } else {
                HStack(spacing: 5) {
                    switch section.kind {
                    case .starred:
                        Image(systemName: "star.fill")
                            .font(.system(size: 9 * fontScale))
                            .foregroundStyle(.orange)
                        Text(section.title)
                        StarredHeaderCount(shownCount: section.threads.count { $0.isStarred })
                    case .vip(let hidden, let foldable):
                        Image(systemName: "person.fill")
                            .font(.system(size: 9 * fontScale))
                            .foregroundStyle(Color.notionAccent)
                        Text(section.title)
                        vipHeaderDetail(shown: section.threads.count,
                                        hidden: hidden, foldable: foldable)
                    case .group:
                        Text(section.title)
                    }
                }
                .font(.system(size: 12 * fontScale, weight: .semibold))
                .foregroundStyle(.secondary)
                }
            } footer: {
                // The air lives AFTER each group, so every gap between
                // groups is this exact height. The pinned sections sit
                // closer together; the divider sets off the rest.
                Color.clear.frame(height: (section.isPinned ? 18 : 40) * fontScale)
            }
        }
        if store.hasMoreThreads || store.isLoadingMore {
            Section {
                Button {
                    store.loadMoreThreads()
                } label: {
                    HStack {
                        Spacer()
                        if store.isLoadingMore {
                            ProgressView().controlSize(.small)
                            Text("Loading older…")
                                .font(.system(size: 12 * fontScale))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Load older conversations")
                                .font(.system(size: 12 * fontScale))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .disabled(store.isLoadingMore)
                // Near-end auto-load so deep scroll feels continuous.
                .onAppear { store.loadMoreThreads() }
            }
        }
    }

    /// Where the pinned sections end and the Inbox by date begins.
    private var restDivider: some View {
        Text("Everything else")
            .font(.system(size: 12 * fontScale, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.primary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: PMRadius.sm))
            .listRowSeparator(.hidden)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("restDivider")
    }

    @ViewBuilder
    private func vipHeaderDetail(shown: Int, hidden: Int, foldable: Bool) -> some View {
        if hidden > 0 || foldable {
            if hidden > 0 {
                Text("\(shown) of \(shown + hidden)")
                    .fontWeight(.regular).monospacedDigit()
            }
            Spacer(minLength: 8)
            Button(hidden > 0 ? "Show \(hidden) more" : "Show fewer", action: onToggleVIPs)
                .buttonStyle(.plain)
                .foregroundStyle(Color.notionAccent)
                .help(hidden > 0
                      ? "The other VIP conversations are in their place by date."
                      : "Show only the newest VIP conversations here.")
                .accessibilityIdentifier("toggleVIPs")
        }
    }

    /// Labels view header: the label name as its colored Notion-style pill,
    /// plus a count and a collapse chevron; clicking folds the section.
    private func labelSectionHeader(_ title: String, count: Int) -> some View {
        let tint = title == "No label" ? Color.secondary : store.labelTint(anyAccount: title)
        let folded = collapsedLabels.contains(title)
        return Button {
            onToggleCollapsed(title)
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12 * fontScale, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(tint.opacity(ThreadRowPillChrome.softTint.fillOpacity),
                                in: Capsule())
                Text("\(count)")
                    .font(.system(size: 11 * fontScale).monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9 * fontScale, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(folded ? 0 : 90))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One line per account that needs sign-in. It stays until the account is
/// signed in again: background sync skips these accounts, so without it their
/// new mail would stop with no visible reason.
struct SignInWarningBar: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        ForEach(store.accounts.filter { store.accountsNeedingReauth.contains($0.id) }) { account in
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(.orange)
                Text("\(account.id) is signed out. New mail does not arrive.")
                    .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    .help("Google no longer accepts the saved sign-in for \(account.id).")
                Spacer(minLength: 8)
                Button(store.connectingAccount ? "Signing in…" : "Sign in") {
                    store.addAccount(reauthorizing: account.id)
                }
                .controlSize(.small)
                .disabled(store.connectingAccount)
                .accessibilityLabel("Sign in to \(account.id)")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.orange.opacity(0.12))
            .accessibilityIdentifier("signInWarning.\(account.id)")
            Divider()
        }
    }
}

/// One list row with everything attached to it: background, swipe actions,
/// context menu. A view of its own, not inline in the `ForEach`, so a layout
/// pass over a long list only makes this small value per loaded thread.
/// SwiftUI compares it and skips the body when the thread and its display
/// strings are unchanged. Inline, one star or archive rebuilt the swipe
/// actions and the menu of every loaded row (~300 ms at 1,100 rows).
///
/// `.tag` and `.id` stay at the `ForEach`, where `List(selection:)` finds
/// them (see `ThreadSelectionList`). Store reads in the body are tracked per
/// row by Observation, so they do not need to be in `==`.
private struct ThreadListRow: View, Equatable {
    @Environment(MailStore.self) private var store
    let thread: MailThread
    let display: ThreadRowDisplay

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.thread == rhs.thread && lhs.display == rhs.display
    }

    var body: some View {
        let checked = store.checkedThreadIds.contains(thread.id)
        FocusedThreadRow(
            model: ThreadRowModel(
                thread: thread,
                isFocused: false,
                isChecked: checked,
                multiSelectActive: !store.checkedThreadIds.isEmpty,
                category: store.aiCategories[thread.id],
                display: display),
            onToggleCheck: { shift in
                store.toggleChecked(thread.id, extendRange: shift)
            },
            onOpenIfFocused: { store.requestOpenSelected() },
            onStar: { store.toggleStar(thread) },
            onArchive: { store.archive(thread) },
            onSnooze: { store.mailboxOverlay = .snoozeThread(thread) },
            onTrash: { store.trash(thread) }
        )
        .accessibilityIdentifier("threadRow.\(thread.id)")
        // Notion Mail-style: READ rows recede on a grey wash (adapts to dark
        // mode); unread rows sit on the plain background and pop.
        .listRowBackground(
            checked
                ? Color.notionAccent.opacity(0.10)
                : (thread.isUnread ? Color.clear : Color.primary.opacity(0.05)))
        .swipeActions(edge: .trailing) {
            Button { store.archive(thread) } label: {
                Label("Archive", systemImage: "archivebox")
            }.tint(.green)
            Button(role: .destructive) { store.trash(thread) } label: {
                Label("Trash", systemImage: "trash")
            }
        }
        .contextMenu { ThreadRowMenu(thread: thread) }
    }
}

/// Right-click menu for one row. A separate view so its items are built when
/// the menu opens, not whenever the row updates.
private struct ThreadRowMenu: View {
    @Environment(MailStore.self) private var store
    let thread: MailThread

    var body: some View {
        // `inDrafts` (live DRAFT only) — not labels.contains("DRAFT"), which
        // is the historical union and stays true after discarded DRAFT+TRASH
        // (Fund Expense / Anna). Edit/Delete would no-op on those threads.
        if thread.inDrafts {
            Button("Edit Draft") { store.editDraft(inThread: thread) }
            Button("Delete Draft", role: .destructive) {
                if let draft = store.newestDraft(inThread: thread.id) {
                    store.confirmingDraftDelete = draft
                }
            }
            Divider()
        }
        Button("Archive") { store.archive(thread) }
        Button(thread.isStarred ? "Unstar" : "Star") { store.toggleStar(thread) }
        Button(thread.isUnread ? "Mark Read" : "Mark Unread") {
            store.setRead(thread, read: thread.isUnread)
        }
        Menu("Snooze") {
            // Its own view so the presets (daypart math + one date format
            // per preset) are computed when the submenu is materialized,
            // not for every row whenever the section body runs.
            SnoozePresetMenuItems(thread: thread)
            Button("Pick date & time…") { store.mailboxOverlay = .snoozeThread(thread) }
            if thread.snoozeUntil != nil {
                Button("Unsnooze") { store.snooze(thread, until: nil) }
            }
        }
        Menu("Remind me") {
            Button("Tomorrow") { store.setReminder(thread, after: 1) }
            Button("In 3 days") { store.setReminder(thread, after: 3) }
            Button("In a week") { store.setReminder(thread, after: 7) }
            if thread.reminderAt != nil {
                Button("Clear reminder") { store.setReminder(thread, after: nil) }
            }
        }
        // `fromEmail` is the denormalized newest-sender address, so building
        // the menu never queries the database.
        if thread.fromEmail.contains("@"),
           let vipAction = ParticipantMenuVIP.action(
               email: thread.fromEmail,
               vipEmails: store.vipEmails,
               ownEmails: store.ownEmailAddresses) {
            Divider()
            Button(ParticipantMenuVIP.title(for: vipAction)) {
                switch vipAction {
                case .add(let e): store.addVIP(e)
                case .remove(let e): store.removeVIP(e)
                }
            }
        }
        Divider()
        Button("Copy Gmail Link") { store.copyThreadLink(thread) }
        Divider()
        Button(thread.inSpam ? "Not Spam" : "Mark as Spam") {
            if thread.inSpam { store.markNotSpam(thread) } else { store.markSpam(thread) }
        }
        Button("Trash", role: .destructive) { store.trash(thread) }
    }
}

/// Snooze presets for one row's context menu. A separate view so
/// `SnoozePresets.presets()` runs once when the menu is built for display —
/// with "now" at open time, so the anchors are never stale — instead of per
/// row on every list body pass.
private struct SnoozePresetMenuItems: View {
    @Environment(MailStore.self) private var store
    let thread: MailThread

    var body: some View {
        // Same daypart-aware list as the snooze sheet (includes "This
        // morning" after midnight; drops anchors already past).
        // Key on date: titles can merge on collisions ("Tomorrow morning ·
        // This weekend") and dates are unique after SnoozePresets.dedup.
        ForEach(SnoozePresets.presets(), id: \.date) { preset in
            Button("\(preset.title) (\(SnoozeDateParser.format(preset.date)))") {
                store.snooze(thread, until: preset.date)
            }
        }
    }
}

/// Per-row focus isolation. Every realized row observes `ListFocusState`,
/// but this body is only a struct copy and a comparison; the `ThreadRow`
/// under it is `.equatable()`, so a focus move re-renders exactly the two
/// rows whose `isFocused` flipped.
private struct FocusedThreadRow: View {
    @EnvironmentObject private var listFocus: ListFocusState
    let model: ThreadRowModel
    let onToggleCheck: (Bool) -> Void
    let onOpenIfFocused: () -> Void
    let onStar: () -> Void
    let onArchive: () -> Void
    let onSnooze: () -> Void
    let onTrash: () -> Void

    var body: some View {
        var focused = model
        focused.isFocused = listFocus.id == model.thread.id
        return ThreadRow(
            model: focused,
            onToggleCheck: onToggleCheck,
            onOpenIfFocused: onOpenIfFocused,
            onStar: onStar,
            onArchive: onArchive,
            onSnooze: onSnooze,
            onTrash: onTrash
        )
        .equatable()
    }
}

/// Notion Mail-style filter chips above the list, with click-to-refresh.
struct FilterBar: View {
    @Environment(MailStore.self) var store
    /// `@Environment` has no projected value, so controls that need two-way
    /// access to the store go through this instead of `$store`.
    private var bound: Bindable<MailStore> { Bindable(store) }
    @State private var showCategoriesPopover = false
    @State private var showLabelsPopover = false
    @State private var labelQuery = ""
    @State private var filterQuery = ""
    @State private var datePopoverTitle: String?
    @State private var editingField: FilterField?
    @State private var fieldDraft = ""
    @State private var fieldExclude = false
    @State private var showMore = false
    @AppStorage("groupBy") private var groupByRaw = GroupBy.date.rawValue
    @AppStorage("showCategoryChip") private var showCategoryChip = true
    @AppStorage("showFilterChip") private var showFilterChip = true

    private var defaultChips: FilterChips { FilterChips.defaults(for: store.selectedView) }

    enum FilterField {
        case from, to, cc, bcc, subject, label

        var title: String {
            switch self {
            case .from: return "From"
            case .to: return "To"
            case .cc: return "Cc"
            case .bcc: return "Bcc"
            case .subject: return "Subject"
            case .label: return "Label"
            }
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    // Categories — the one always-visible chip, like Notion Mail.
                    if showCategoryChip {
                        Button {
                            showCategoriesPopover = true
                        } label: {
                            chipLabel("Categories: \(store.chips.category.title)",
                                      icon: "bookmark.fill",
                                      active: store.chips.category.isActive)
                        }
                        .buttonStyle(.plain)
                        // Lead-edge anchor: chip title grows right when toggles
                        // change ("Not Forums, …" → "…, Updates"); center-anchor
                        // would slide the open popover under the cursor.
                        .popover(isPresented: $showCategoriesPopover,
                                 attachmentAnchor: .point(.bottomLeading),
                                 arrowEdge: .bottom) {
                            CategoriesPopover()
                        }
                    }

                    // Always-visible quick filters, Notion Mail-style:
                    // Labels dropdown, Is unread, Show archived.
                    labelsChip
                    quickChip("Is unread", icon: "envelope.badge",
                              active: store.chips.unreadOnly) {
                        store.chips.read = store.chips.unreadOnly ? .any : .unread
                    }
                    quickChip("Show archived", icon: "archivebox",
                              active: store.chips.showArchived) {
                        store.chips.showArchived.toggle()
                    }

                    // Chips for whatever other filters are active, each removable.
                    if store.chips.readOnly { activeChip("Read") { store.chips.read = .any } }
                    if store.chips.showSent { activeChip("Sent") { store.chips.showSent = false } }
                    if store.chips.hasAttachmentOnly { activeChip("Attachment") { store.chips.attachments = .any } }
                    if store.chips.noAttachmentOnly { activeChip("No attachment") { store.chips.attachments = .any } }
                    if store.chips.calendarOnly { activeChip("Calendar events") { store.chips.calendar = .any } }
                    if store.chips.hideCalendar { activeChip("No calendar events") { store.chips.calendar = .any } }
                    if let window = store.chips.dateWindow {
                        activeChip("Date: \(window.title)") { store.chips.dateWindow = nil }
                    }
                    if !store.chips.senderContains.isEmpty {
                        activeChip("From\(store.chips.senderExclude ? " ≠" : ":") \(store.chips.senderContains)") {
                            store.chips.senderContains = ""
                        }
                    }
                    if !store.chips.toContains.isEmpty {
                        activeChip("To: \(store.chips.toContains)") { store.chips.toContains = "" }
                    }
                    if !store.chips.ccContains.isEmpty {
                        activeChip("Cc: \(store.chips.ccContains)") { store.chips.ccContains = "" }
                    }
                    if !store.chips.bccContains.isEmpty {
                        activeChip("Bcc: \(store.chips.bccContains)") { store.chips.bccContains = "" }
                    }
                    if !store.chips.subjectContains.isEmpty {
                        activeChip("Subject: \(store.chips.subjectContains)") { store.chips.subjectContains = "" }
                    }

                    // Everything else lives behind one "+ Filter" (Ctrl-F).
                    filterButton
                }
            }

            Spacer(minLength: 4)

            // View options: grouping + which chips to show.
            Menu {
                Picker("Group by", selection: $groupByRaw) {
                    ForEach(GroupBy.allCases, id: \.rawValue) { g in
                        Label(g.title, systemImage: g.icon).tag(g.rawValue)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("Show Categories filter", isOn: $showCategoryChip)
                Toggle("Show + Filter", isOn: $showFilterChip)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Group and display options")

            // Click to update.
            Button {
                Task { await store.syncAll() }
            } label: {
                HStack(spacing: 4) {
                    if store.demoMode {
                        Image(systemName: "sparkles.rectangle.stack")
                        Text("Demo inbox")
                    } else if store.isOffline && store.syncStatus.isEmpty {
                        // Cached mail stays browsable; queued work is counted
                        // here instead of repeated in an error banner.
                        Image(systemName: "wifi.slash")
                        Text(offlineStatus)
                            .accessibilityIdentifier("syncStatusOffline")
                    } else if store.syncStatus.isEmpty {
                        Image(systemName: "arrow.clockwise")
                        if let last = lastSync {
                            Text(last, format: .relative(presentation: .named))
                        }
                    } else {
                        ProgressView().controlSize(.mini)
                        Text(store.syncStatus)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 104, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .help(store.demoMode ? "Fictional mail — syncing is disabled"
                  : store.isOffline ? "\(offlineStatus). Click to retry."
                  : store.syncStatus.isEmpty ? "Sync now (Cmd-Shift-R)" : store.syncStatus)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store.demoMode)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    /// The "+ Filter" chip. Rendered as an invisible anchor when hidden so
    /// Ctrl-F can still open the popover.
    @ViewBuilder
    private var filterButton: some View {
        Group {
            if showFilterChip {
                Button {
                    store.showFilterMenu = true
                } label: {
                    chipLabel("Filter", icon: "plus", active: false)
                }
                .buttonStyle(.plain)
                .help("Filter (Ctrl-F)")
            } else {
                Color.clear.frame(width: 1, height: 1)
            }
        }
        .popover(isPresented: bound.showFilterMenu, arrowEdge: .bottom) {
            filterPopover
        }
        .onChange(of: store.showFilterMenu) {
            if store.showFilterMenu { editingField = nil; showMore = false; filterQuery = "" }
        }
    }

    /// Notion Mail-style filter menu: primary filters, "More filters"
    /// expansion, and per-field editors.
    @ViewBuilder
    private var filterPopover: some View {
        Group {
            if let field = editingField {
                fieldEditor(field)
            } else {
                filterMenu
            }
        }
        .padding(10)
        .frame(width: 260)
    }

    /// One entry in the "+ Filter" menu. Data-driven so the menu can be
    /// searched (type to narrow across the whole set, primary + "More").
    struct FilterOption: Identifiable {
        enum Kind {
            case field(FilterField)
            case date(String)
            case categories
            case mutate((inout FilterChips) -> Void)
            case showCategory(String)
            case hideCategory(String)
        }
        let icon: String
        let title: String
        let primary: Bool
        let kind: Kind
        var id: String { title }
    }

    /// The full ordered filter list. `primary` ones show before "More filters".
    private var filterOptions: [FilterOption] {
        [
            .init(icon: "person.crop.circle", title: "From", primary: true, kind: .field(.from)),
            .init(icon: "paperclip", title: "Has attachments", primary: true,
                  kind: .mutate { $0.attachments = .present }),
            .init(icon: "calendar", title: "Date", primary: true, kind: .date("Date")),
            .init(icon: "calendar.badge.clock", title: "Only show calendar events", primary: true,
                  kind: .mutate { $0.calendar = .present }),
            .init(icon: "person.2", title: "Show \"social\" emails", primary: true,
                  kind: .showCategory("CATEGORY_SOCIAL")),
            .init(icon: "megaphone", title: "Show \"promotional\" emails", primary: true,
                  kind: .showCategory("CATEGORY_PROMOTIONS")),
            .init(icon: "tag", title: "Labels", primary: false, kind: .field(.label)),
            .init(icon: "bookmark", title: "Categories", primary: false, kind: .categories),
            .init(icon: "at", title: "To", primary: false, kind: .field(.to)),
            .init(icon: "at.badge.plus", title: "Cc", primary: false, kind: .field(.cc)),
            .init(icon: "eye.slash", title: "Bcc", primary: false, kind: .field(.bcc)),
            .init(icon: "textformat", title: "Subject", primary: false, kind: .field(.subject)),
            .init(icon: "clock.arrow.circlepath", title: "Received date", primary: false,
                  kind: .date("Received date")),
            .init(icon: "paperplane", title: "Show sent", primary: false,
                  kind: .mutate { $0.showSent = true }),
            .init(icon: "archivebox", title: "Show archived", primary: false,
                  kind: .mutate { $0.showArchived = true }),
            .init(icon: "envelope.open", title: "Is read", primary: false,
                  kind: .mutate { $0.read = .read }),
            .init(icon: "envelope.badge", title: "Is unread", primary: false,
                  kind: .mutate { $0.read = .unread }),
            .init(icon: "paperclip.badge.ellipsis", title: "No attachments", primary: false,
                  kind: .mutate { $0.attachments = .absent }),
            .init(icon: "calendar.badge.minus", title: "Hide calendar events", primary: false,
                  kind: .mutate { $0.calendar = .absent }),
            .init(icon: "bubble.left.and.bubble.right", title: "Show \"forums\" emails", primary: false,
                  kind: .showCategory("CATEGORY_FORUMS")),
            .init(icon: "bubble.left.and.bubble.right", title: "Hide \"forums\" emails", primary: false,
                  kind: .hideCategory("CATEGORY_FORUMS")),
            .init(icon: "info.circle", title: "Show \"updates\" emails", primary: false,
                  kind: .showCategory("CATEGORY_UPDATES")),
            .init(icon: "info.circle", title: "Hide \"updates\" emails", primary: false,
                  kind: .hideCategory("CATEGORY_UPDATES")),
        ]
    }

    private var filterMenu: some View {
        VStack(alignment: .leading, spacing: 1) {
            SearchField(prompt: "Search filters", text: $filterQuery, compact: true) {
                // Enter applies the first match (skipping the date rows, whose
                // action is their own sub-popover).
                let q = filterQuery.trimmingCharacters(in: .whitespaces).lowercased()
                guard !q.isEmpty,
                      let first = filterOptions.first(where: {
                          $0.title.lowercased().contains(q) && !isDateOption($0)
                      })
                else { return }
                activate(first)
            }
            .padding(.bottom, 4)

            let q = filterQuery.trimmingCharacters(in: .whitespaces).lowercased()
            if q.isEmpty {
                // Default layout: primary filters, then the "More filters" set.
                ForEach(filterOptions.filter(\.primary)) { optionRow($0) }
                if !showMore {
                    FilterMenuRow(icon: "ellipsis", title: "More filters") { showMore = true }
                } else {
                    Divider().padding(.vertical, 4)
                    ForEach(filterOptions.filter { !$0.primary }) { optionRow($0) }
                }
            } else {
                // Search across everything at once.
                let matches = filterOptions.filter { $0.title.lowercased().contains(q) }
                if matches.isEmpty {
                    Text("No filters match “\(filterQuery)”")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .padding(.vertical, 6).padding(.horizontal, 6)
                } else {
                    ForEach(matches) { optionRow($0) }
                }
            }

            if store.chips != defaultChips {
                Divider().padding(.vertical, 4)
                HStack {
                    Button("Clear all") { store.chips = defaultChips }
                    Spacer()
                    if savedViewBase != nil {
                        Button("Save as view…") { saveAsView() }
                    }
                }
                .font(.system(size: 12))
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
            }
        }
    }

    /// Renders one filter option. Date options keep their sub-popover; the rest
    /// are plain action rows.
    @ViewBuilder
    private func optionRow(_ option: FilterOption) -> some View {
        switch option.kind {
        case .date(let title):
            dateRow(icon: option.icon, title: title)
        default:
            FilterMenuRow(icon: option.icon, title: option.title) { activate(option) }
        }
    }

    private func isDateOption(_ option: FilterOption) -> Bool {
        if case .date = option.kind { return true }
        return false
    }

    private func activate(_ option: FilterOption) {
        switch option.kind {
        case .field(let field):
            beginEditing(field)
        case .date:
            break   // handled by dateRow's own popover
        case .categories:
            store.showFilterMenu = false
            DispatchQueue.main.async { showCategoriesPopover = true }
        case .mutate(let mutate):
            set(mutate)
        case .showCategory(let cat):
            showCategory(cat)
        case .hideCategory(let cat):
            hideCategory(cat)
        }
    }

    /// "Date" / "Received date": a plain FilterMenuRow that opens a popover of
    /// relative windows. Using a Button (not a borderless Menu) keeps the
    /// icon/text column pixel-aligned with the other rows — the menu style
    /// insets its own label, which pushed this row left of the rest.
    private func dateRow(icon: String, title: String) -> some View {
        FilterMenuRow(icon: icon, title: title,
                      trailing: store.chips.dateWindow != nil ? "chevron.right" : nil) {
            datePopoverTitle = title
        }
        .popover(isPresented: Binding(
            get: { datePopoverTitle == title },
            set: { if !$0 { datePopoverTitle = nil } }
        ), arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(DateWindow.allCases, id: \.rawValue) { window in
                    FilterMenuRow(
                        icon: store.chips.dateWindow == window ? "checkmark" : "circle",
                        title: window.title
                    ) {
                        store.chips.dateWindow = window
                        datePopoverTitle = nil
                        store.showFilterMenu = false
                    }
                }
                if store.chips.dateWindow != nil {
                    Divider().padding(.vertical, 4)
                    FilterMenuRow(icon: "xmark.circle", title: "Anytime") {
                        store.chips.dateWindow = nil
                        datePopoverTitle = nil
                        store.showFilterMenu = false
                    }
                }
            }
            .padding(8)
            .frame(width: 180)
        }
    }

    /// Editor pane for text filters (From/To/Cc/Bcc/Subject) and Labels.
    @ViewBuilder
    private func fieldEditor(_ field: FilterField) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button { editingField = nil } label: {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                Text(field.title).font(.system(size: 12, weight: .semibold))
                if field == .from || field == .label {
                    Menu(fieldExclude ? "does not contain" : "contains") {
                        Button("contains") { fieldExclude = false }
                        Button("does not contain") { fieldExclude = true }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            if field == .label {
                Picker("", selection: bound.chips.labelId) {
                    Text("Any").tag(String?.none)
                    ForEach(allLabels, id: \.gmailLabelId) { label in
                        Text(label.name).tag(String?.some(label.gmailLabelId))
                    }
                }
                .labelsHidden()
                .onChange(of: store.chips.labelId) {
                    store.chips.labelName = allLabels.first { $0.gmailLabelId == store.chips.labelId }?.name
                    store.chips.labelExclude = fieldExclude
                }
            } else {
                TextField(field == .subject ? "Subject contains…" : "Name or address…",
                          text: $fieldDraft)
                    .onSubmit { apply(field) }
                if field == .from {
                    // Sender suggestions with favicons, Notion Mail-style.
                    ForEach(store.contactSuggestions(for: fieldDraft), id: \.email) { contact in
                        Button {
                            store.chips.senderContains = contact.email
                            store.chips.senderExclude = fieldExclude
                            store.showFilterMenu = false
                        } label: {
                            HStack(spacing: 6) {
                                FaviconView(email: contact.email)
                                (Text(contact.name.isEmpty ? contact.email : contact.name)
                                 + Text(contact.name.isEmpty ? "" : "  \(contact.email)")
                                    .foregroundColor(.secondary))
                                    .font(.system(size: 12)).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack {
                    Spacer()
                    Button("Apply") { apply(field) }
                        .controlSize(.small)
                        .disabled(fieldDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(4)
    }

    private func beginEditing(_ field: FilterField) {
        switch field {
        case .from:
            fieldDraft = store.chips.senderContains
            fieldExclude = store.chips.senderExclude
        case .to: fieldDraft = store.chips.toContains
        case .cc: fieldDraft = store.chips.ccContains
        case .bcc: fieldDraft = store.chips.bccContains
        case .subject: fieldDraft = store.chips.subjectContains
        case .label: fieldExclude = store.chips.labelExclude
        }
        editingField = field
    }

    private func apply(_ field: FilterField) {
        let value = fieldDraft.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        switch field {
        case .from:
            store.chips.senderContains = value
            store.chips.senderExclude = fieldExclude
        case .to: store.chips.toContains = value
        case .cc: store.chips.ccContains = value
        case .bcc: store.chips.bccContains = value
        case .subject: store.chips.subjectContains = value
        case .label: break
        }
        store.showFilterMenu = false
    }

    /// Mutate the chips and dismiss the popover.
    private func set(_ mutate: (inout FilterChips) -> Void) {
        mutate(&store.chips)
        store.showFilterMenu = false
    }

    private func showCategory(_ cat: String) {
        store.chips.category.show.insert(cat)
        store.chips.category.hide.remove(cat)
        store.showFilterMenu = false
    }

    private func hideCategory(_ cat: String) {
        store.chips.category.hide.insert(cat)
        store.chips.category.show.remove(cat)
        store.showFilterMenu = false
    }

    /// The mailbox on screen written as saved-view fields; nil when a saved
    /// view cannot express it (Trash, Drafts, a saved view…), which hides
    /// "Save as view…". A saved view is an inbox view unless these say so.
    private var savedViewBase: SavedViewBase.Fields? {
        let source: SavedViewBase.Source
        switch store.selectedView {
        case .inbox: source = .inbox
        case .account(let account): source = .account(account)
        case .promotions: source = .promotions
        case .social: source = .social
        case .starred: source = .starred
        case .allMail: source = .allMail
        case .sent: source = .sent
        case .label(let account, let labelId, let name):
            source = .label(account: account, labelId: labelId, name: name)
        case .snoozed, .labels, .reminders, .drafts, .scheduled, .outbox, .trash, .spam, .saved:
            source = .unsupported
        }
        return SavedViewBase.fields(
            for: source,
            activeAccountId: store.activeAccountId,
            chipsLabelId: store.chips.labelId,
            chipsLabelName: store.chips.labelName,
            chipsLabelExclude: store.chips.labelExclude,
            chipsShowArchived: store.chips.showArchived,
            chipsCategoryShow: store.chips.category.show)
    }

    private func saveAsView() {
        guard let base = savedViewBase else { return }
        // The chips as the saved view needs them: the base mailbox folded in.
        var chips = store.chips
        chips.labelId = base.labelId
        chips.labelName = base.labelName
        chips.labelExclude = base.labelExclude
        chips.showArchived = base.showArchived
        chips.category.show = base.categoryShow
        var v = SavedView.empty()
        v.name = store.selectedView.title + " (filtered)"
        v.accountId = base.accountId
        // Structured fields keep the ViewEditor form usable; chipsJSON captures
        // the FULL filter set (to/cc/bcc, subject, date, calendar, exclude
        // modes…) so the saved view is lossless.
        v.labelId = chips.labelId
        v.unreadOnly = chips.unreadOnly
        v.starredOnly = base.starredOnly
        v.showArchived = chips.showArchived
        v.hasAttachmentOnly = chips.hasAttachmentOnly
        v.senderContains = chips.senderContains
        if chips.category.hide.isSuperset(of: SavedViewFold.promotionsAndSocial) {
            v.excludePromotions = true
        }
        if let cat = chips.category.show.first {
            v.category = cat
        }
        v.chipsJSON = try? JSONEncoder().encode(chips)
        store.showFilterMenu = false
        store.editingView = v
    }

    private func activeChip(_ title: String, remove: @escaping () -> Void) -> some View {
        ActiveFilterChip(title: title, remove: remove)
    }

    private var offlineStatus: String {
        OfflinePolicy.offlineStatusLabel(
            queuedSends: store.scheduledSends.filter {
                OfflinePolicy.isWaitingForConnection(sendAt: $0.sendAt)
            }.count,
            localDrafts: store.localDrafts.count,
            pendingEdits: store.pendingThreadOpCount)
    }

    private var lastSync: Date? {
        // Oldest last-sync across accounts (nil when none have synced).
        // Timestamps live on lastSyncByAccount, not on published Account rows.
        store.lastSyncByAccount.values.min()
    }

    private var allLabels: [LabelRow] {
        // Scoped to the account the sidebar is on; every account's labels
        // only in the unified (all-accounts) view.
        let labels = store.activeAccountId.map { store.userLabels(forAccount: $0) }
            ?? store.labelsByAccount.values.flatMap { $0 }
        var seen = Set<String>()
        // Dedupe by the account-scoped row id: raw Gmail label ids (Label_1, Label_9…)
        // collide across accounts and would silently drop labels.
        return labels.filter { seen.insert($0.id).inserted }.sorted { $0.name < $1.name }
    }

    /// A persistent toggle chip: highlighted while its filter is on.
    private func quickChip(_ title: String, icon: String, active: Bool,
                           toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            chipLabel(title, icon: icon, active: active)
        }
        .buttonStyle(.plain)
    }

    /// "Labels" dropdown chip: shows the active label filter, or opens a
    /// picker of all user labels.
    private var labelsChip: some View {
        Button {
            labelQuery = ""
            showLabelsPopover = true
        } label: {
            if let name = store.chips.labelName {
                // Active: label's own color as a leading dot; same hover lift
                // as FilterChipLabel so the pill doesn't feel dead.
                ActiveLabelChipLabel(
                    name: "\(store.chips.labelExclude ? "≠ " : "")\(name)",
                    tint: store.labelTint(anyAccount: name)
                )
            } else {
                chipLabel("Labels", icon: "tag", active: false)
            }
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showLabelsPopover, arrowEdge: .bottom) {
            labelsPopover
        }
    }

    /// The Labels chip dropdown: a searchable, color-dotted list of the user's
    /// labels, a clear action when a filter is active, and a shortcut into the
    /// organizer (colors + drag ordering).
    private var labelsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            SearchField(prompt: "Search labels", text: $labelQuery, compact: true)

            if store.chips.labelName != nil {
                FilterMenuRow(icon: "xmark.circle", title: "Clear label filter") {
                    store.chips.labelId = nil
                    store.chips.labelName = nil
                    showLabelsPopover = false
                }
                Divider()
            }

            let matches = filteredLabels
            if allLabels.isEmpty {
                Text("No labels yet")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else if matches.isEmpty {
                Text("No labels match “\(labelQuery)”")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(matches, id: \.id) { label in
                            labelFilterRow(label)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }

            Divider()
            FilterMenuRow(icon: "slider.horizontal.3", title: "Organize labels…") {
                showLabelsPopover = false
                store.showLabelOrganizer = true
            }
        }
        .padding(10)
        .frame(width: 240)
    }

    /// One selectable label row: a colored dot, the name, and a check when it's
    /// the active filter.
    private func labelFilterRow(_ label: LabelRow) -> some View {
        let selected = store.chips.labelId == label.gmailLabelId
        let tint = store.labelTint(label.name, account: label.accountId)
        return Button {
            store.chips.labelId = label.gmailLabelId
            store.chips.labelName = label.name
            store.chips.labelExclude = false
            showLabelsPopover = false
        } label: {
            HStack(spacing: 8) {
                Circle().fill(tint).frame(width: 9, height: 9)
                Text(LabelSearch.highlighted(label.name, query: labelQuery))
                    .font(.system(size: 12.5)).lineLimit(1)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.notionAccent)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverTint()
    }

    private var filteredLabels: [LabelRow] {
        // Same per-token, locale-insensitive matching as the label picker.
        allLabels.filter { LabelSearch.matches($0.name, query: labelQuery) }
    }

    private func chipLabel(_ title: String, icon: String, active: Bool) -> some View {
        FilterChipLabel(title: title, icon: icon, active: active)
    }
}

/// Notion Mail-style filter chip: icon rests muted and lights up on hover,
/// with a slightly brighter pill fill. Active chips stay accent-tinted and
/// only lift the fill so the blue doesn't fight the hover cue.
private struct FilterChipLabel: View {
    let title: String
    let icon: String
    let active: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(iconColor)
            Text(title)
                .font(.caption)
                .foregroundStyle(textColor)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(fill, in: Capsule())
        .contentShape(Capsule())
        // Hover only — active/inactive toggles stay instant so keyboard and
        // programmatic flips don't fade.
        .animation(PMMotion.interactive, value: hovering)
        .onHover { hovering = $0 }
    }

    private var iconColor: Color {
        if active { return .notionAccent }
        // Rest muted → primary on hover: the Notion "icons light up" feedback.
        return hovering ? .primary : .secondary
    }

    private var textColor: Color {
        if active { return .notionAccent }
        return hovering ? .primary : .secondary
    }

    private var fill: Color {
        if active {
            return Color.notionAccent.opacity(hovering ? 0.22 : 0.16)
        }
        return Color.secondary.opacity(hovering ? 0.16 : 0.10)
    }
}

/// Removable filter pill (From/Date/…): same accent fill + hover lift as the
/// active Labels chip so the bar stays visually uniform.
private struct ActiveFilterChip: View {
    let title: String
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(Color.notionAccent)
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    .pmHitTarget(extra: 8)
            }
            .buttonStyle(PressScaleButtonStyle()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color.notionAccent.opacity(hovering ? 0.22 : 0.16), in: Capsule())
        .contentShape(Capsule())
        .animation(PMMotion.interactive, value: hovering)
        .onHover { hovering = $0 }
    }
}

/// Active Labels chip: colored dot + name, with the same hover fill lift as
/// `FilterChipLabel` so the filter bar feels uniform.
private struct ActiveLabelChipLabel: View {
    let name: String
    let tint: Color
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 8, height: 8)
            Text(name).font(.caption)
        }
        .foregroundStyle(Color.notionAccent)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color.notionAccent.opacity(hovering ? 0.22 : 0.16), in: Capsule())
        .contentShape(Capsule())
        .animation(PMMotion.interactive, value: hovering)
        .onHover { hovering = $0 }
    }
}

/// Hover tint matching FilterMenuRow, for non-Button rows (the Date menus).
struct FilterRowHoverTint: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(hovering ? Color.primary.opacity(0.05) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .onHover { hovering = $0 }
    }
}

extension View {
    func hoverTint() -> some View { modifier(FilterRowHoverTint()) }
}

/// One row of the Notion Mail-style filter menu: icon + title, hover tint,
/// with an optional trailing glyph (e.g. a chevron for rows that open a
/// submenu).
struct FilterMenuRow: View {
    let icon: String
    let title: String
    var trailing: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title).font(.system(size: 12.5))
                Spacer(minLength: 0)
                if let trailing {
                    Image(systemName: trailing)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(hovering ? Color.primary.opacity(0.05) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Local sender avatar for filter suggestions. Keep contact domains off the
/// network: sender suggestions should not silently query a third-party
/// favicon service.
struct FaviconView: View {
    let email: String

    var body: some View {
        Text(letter)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Color.notionAccent)
            .frame(width: 16, height: 16)
            .background(Color.notionAccent.opacity(0.12), in: Circle())
    }

    private var letter: String {
        let local = email.split(separator: "@").first.map(String.init) ?? email
        return String(local.first ?? "?").uppercased()
    }
}

/// Pre-resolved label chip so rows don't hit `MailStore` during body eval.
/// The tint and the on-selection foreground choice are derived once here
/// (hex parsing + luminance), not in every pill's body.
struct ThreadRowLabelChip: Equatable {
    let name: String
    let colorHex: String?
    let tint: Color
    /// White (vs near-black) title on the blue selection highlight.
    /// Missing/malformed hex → stable mid-tone colors → white title.
    let lightForegroundOnSelection: Bool

    init(name: String, colorHex: String?) {
        self.name = name
        self.colorHex = colorHex
        self.tint = colorHex.flatMap(Color.hexString) ?? Color.stable(for: name)
        self.lightForegroundOnSelection =
            ThreadRowPillChrome.selectionUsesLightForeground(hex: colorHex) ?? true
    }
}

/// Row strings computed once per layout pass (see `recomputeLayout`), not
/// per row body: HTML-entity decoding of subject/snippet, the sorted label
/// chips, and the VoiceOver label (which formats the date).
struct ThreadRowDisplay: Equatable {
    let subject: String
    let snippet: String
    let accessibilityLabel: String
    let labels: [ThreadRowLabelChip]
    /// Which account the row belongs to; nil when the list shows only one.
    let accountTag: String?

    init(thread: MailThread, labels: [ThreadRowLabelChip], accountTag: String? = nil) {
        self.accountTag = accountTag
        subject = thread.subject.isEmpty ? "(no subject)" : thread.subject.decodingHTMLEntities()
        snippet = thread.snippet.decodingHTMLEntities()
        self.labels = labels
        let participants = thread.participants.isEmpty ? thread.fromDisplay : thread.participants
        var parts = [thread.isUnread ? "Unread" : "Read", participants,
                     thread.subject.isEmpty ? "No subject" : thread.subject]
        parts.append(thread.messageCount == 1
            ? "1 message" : "\(thread.messageCount) messages")
        if thread.hasAttachment { parts.append("Has attachment") }
        if thread.isStarred { parts.append("Starred") }
        // Captures "today" at layout time; the list recomputes on
        // NSCalendarDayChanged, same as its date sections.
        parts.append(thread.lastDate.formatted(thread.lastDate.threadListFormat))
        if let accountTag { parts.append("Account \(accountTag)") }
        accessibilityLabel = parts.joined(separator: ", ")
    }
}

/// Display + focus snapshot for one list row. Equatable so key-repeat can
/// skip body rebuilds for rows whose focus/check/content did not change.
struct ThreadRowModel: Equatable {
    let thread: MailThread
    /// Set by `FocusedThreadRow`, the only place that reads list focus.
    var isFocused: Bool
    let isChecked: Bool
    let multiSelectActive: Bool
    let category: String?
    let display: ThreadRowDisplay

    var userLabels: [ThreadRowLabelChip] { display.labels }
}

/// Dense Notion Mail-style single-line row:
/// [check] [dot] participants   subject  snippet…………  [ai] [icons] time
///
/// No `@EnvironmentObject` — observing MailStore made every ↓ re-render every
/// visible row. Actions arrive as closures; body skips when `model` is equal.
struct ThreadRow: View, Equatable {
    @AppStorage("fontScale") private var fontScale = 1.0
    let model: ThreadRowModel
    let onToggleCheck: (Bool) -> Void
    let onOpenIfFocused: () -> Void
    let onStar: () -> Void
    let onArchive: () -> Void
    let onSnooze: () -> Void
    let onTrash: () -> Void
    @State private var hovering = false

    // Closures are deliberately excluded: a skipped body keeps the OLD
    // captures, which is safe only because they capture `store` (stable
    // reference) and `thread` — and `model.thread` is compared, so an equal
    // model implies an equal capture. Anything new a closure captures must be
    // mirrored in `model` or it will go stale. (@AppStorage/@State invalidate
    // through the dynamic-property path and are not gated by ==.)
    static func == (lhs: ThreadRow, rhs: ThreadRow) -> Bool {
        lhs.model == rhs.model
    }

    private var thread: MailThread { model.thread }
    private var isChecked: Bool { model.isChecked }
    /// Show checkboxes when hovering, checked, or any multi-select is active.
    private var showCheckbox: Bool {
        hovering || isChecked || model.multiSelectActive
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            // Notion Mail-style select toggle; shift-click selects a range.
            Button {
                let shift = NSEvent.modifierFlags.contains(.shift)
                onToggleCheck(shift)
            } label: {
                Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14 * fontScale))
                    .foregroundStyle(isChecked ? Color.notionAccent : Color.secondary.opacity(0.55))
                    .frame(width: 16 * fontScale, height: 16 * fontScale)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(showCheckbox ? 1 : 0)
            .help(isChecked ? "Deselect (x)" : "Select (x). Shift-click for a range.")

            Circle()
                .fill(thread.isUnread ? Color.notionAccent : .clear)
                .frame(width: 7, height: 7)

            // Middle content: when this row is already selected (e.g. the
            // Superhuman-style pre-highlighted top row), List(selection:)
            // fires no onChange — a clear overlay requests an explicit open.
            // The overlay is mounted only while selected so it never steals
            // hits from unselected rows (a permanent contentShape + gesture
            // on this HStack hijacks List selection on macOS). Checkbox and
            // trailing hover actions stay outside and keep their own hits.
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    participantsText
                        .font(.system(size: 14 * fontScale))
                        .lineLimit(1)
                    if thread.messageCount > 1 {
                        Text("\(thread.messageCount)")
                            .font(.system(size: 11.5 * fontScale).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 168 * fontScale, alignment: .leading)

                (Text(model.display.subject)
                    .fontWeight(thread.isUnread ? .semibold : .medium)
                    .foregroundColor(thread.isUnread ? .primary : .primary.opacity(0.65))
                 + Text("  \(model.display.snippet)")
                    .foregroundColor(.secondary))
                    .font(.system(size: 14 * fontScale))
                    .lineLimit(1)

                // On-device AI triage bucket, once the thread has been sorted.
                if let category = model.category {
                    let tint = Color.aiCategory(category)
                    let chrome = ThreadRowPillChrome.forFocused(model.isFocused)
                    // AI palette is mid/dark semantic colors — white on selection.
                    let fg: Color = chrome == .onSelection ? .white : tint
                    Text(category)
                        .font(.system(size: 10.5 * fontScale, weight: .medium))
                        .foregroundStyle(fg)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(tint.opacity(chrome.fillOpacity), in: Capsule())
                        .fixedSize()
                }

                Spacer(minLength: 8)
            }
            .overlay {
                if model.isFocused {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { onOpenIfFocused() }
                }
            }

            // Fixed-height trailing area: icons overlay the timestamp on
            // hover so the row never changes size.
            ZStack(alignment: .trailing) {
                HStack(spacing: 5) {
                    if let tag = model.display.accountTag { accountTag(tag) }
                    // User labels as colored pills right before the date,
                    // Notion Mail-style.
                    ForEach(model.userLabels.prefix(2), id: \.name) { chip in
                        labelPill(chip)
                    }
                    if model.userLabels.count > 2 {
                        Text("+\(model.userLabels.count - 2)")
                            .font(.system(size: 11 * fontScale).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if thread.hasAttachment {
                        Image(systemName: "paperclip")
                            .font(.system(size: 12 * fontScale)).foregroundStyle(.secondary)
                    }
                    if thread.reminderAt != nil {
                        Image(systemName: "bell.fill")
                            .font(.system(size: 12 * fontScale)).foregroundStyle(.orange)
                    }
                    if thread.isStarred {
                        Image(systemName: "star.fill")
                            .font(.system(size: 12 * fontScale)).foregroundStyle(.yellow)
                    }
                    Text(thread.lastDate, format: relativeFormat)
                        .font(.system(size: 12 * fontScale).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 52, alignment: .trailing)
                }
                .opacity(hovering ? 0 : 1)

                HStack(spacing: 2) {
                    hoverButton("star", filled: thread.isStarred, action: onStar)
                    hoverButton("archivebox", action: onArchive)
                    hoverButton("clock", action: onSnooze)
                    hoverButton("trash", action: onTrash)
                }
                .opacity(hovering ? 1 : 0)
                .scaleEffect(hovering ? 1 : 0.96)
            }
            // Match the visual icon size (~13pt + small pad). Hit expansion is
            // layout-neutral via pmHitTarget so rows stay dense.
            .frame(height: 18 * fontScale)
            .animation(.easeOut(duration: 0.12), value: hovering)
        }
        .padding(.vertical, 6 * fontScale)
        .padding(.horizontal, 6)
        .background(hovering ? Color.primary.opacity(0.05) : .clear,
                    in: RoundedRectangle(cornerRadius: PMRadius.sm))
        .padding(.horizontal, -6)
        // No contentShape here: it hijacks the List row's click handling on
        // macOS, so clicking a thread would no longer select/open it.
        .onHover { hovering = $0 }
        .pmPointingHandCursor()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.display.accessibilityLabel)
        .accessibilityValue(isChecked ? "Selected for bulk actions" : "Not selected for bulk actions")
        .accessibilityAction(named: isChecked ? "Deselect" : "Select") { onToggleCheck(false) }
        .accessibilityAction(named: "Archive", onArchive)
        .accessibilityAction(named: "Trash", onTrash)
        .accessibilityAction(named: thread.isStarred ? "Unstar" : "Star", onStar)
        .accessibilityAction(named: "Snooze", onSnooze)
    }

    private var participantsDisplay: String {
        thread.participants.isEmpty ? thread.fromDisplay : thread.participants
    }

    /// Gmail/Notion Mail draft cue in the sender column: an orange "Draft"
    /// marker leads the participants ("Draft, Alice"); a thread whose only
    /// message is the draft shows just "Draft". Same orange as the detail
    /// pane's draft card. Concatenated Text so long names truncate at the
    /// tail and the marker never gets squeezed out.
    ///
    /// Uses denorm `inDrafts` (any live `DRAFT` without `TRASH`), not
    /// `labels.contains("DRAFT")`. The historical `labelIds` union keeps
    /// DRAFT from discarded compose attempts (`DRAFT TRASH`) forever, so
    /// the old check left "Draft, me .. Anna" after every discard.
    private var participantsText: Text {
        let names = Text(participantsDisplay)
            .fontWeight(thread.isUnread ? .semibold : .regular)
            .foregroundColor(thread.isUnread ? Color.primary : Color.primary.opacity(0.65))
        let style = ThreadListDraftCue.showsMarker(
            inDrafts: thread.inDrafts,
            messageCount: thread.messageCount,
            participants: participantsDisplay)
        guard style != .none else { return names }
        let marker = Text("Draft").fontWeight(.medium).foregroundColor(.orange)
        if style == .draftOnly { return marker }
        return marker + Text(", ").foregroundColor(.secondary) + names
    }

    /// Notion-style label pill: soft tinted capsule when idle; high-contrast
    /// text on a stronger tint fill when selected so the chip stays legible
    /// on the blue list highlight (white on dark tints, near-black on pale).
    private func labelPill(_ chip: ThreadRowLabelChip) -> some View {
        let tint = chip.tint
        let chrome = ThreadRowPillChrome.forFocused(model.isFocused)
        let fg: Color = {
            guard chrome == .onSelection else { return tint }
            return chip.lightForegroundOnSelection ? .white : Color.black.opacity(0.85)
        }()
        return Text(chip.name)
            .font(.system(size: 10.5 * fontScale, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(fg)
            .padding(.horizontal, 8).padding(.vertical, 2.5)
            .background(tint.opacity(chrome.fillOpacity), in: Capsule())
    }

    /// Dot in the account's avatar color plus its short name. Plain text, not
    /// a pill, so it does not read as a Gmail label.
    private func accountTag(_ tag: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color.stable(for: thread.accountId))
                .frame(width: 6, height: 6)
            Text(tag)
                .font(.system(size: 11 * fontScale))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: 110 * fontScale, alignment: .trailing)
        .help(thread.accountId)
    }

    private func hoverButton(_ icon: String, filled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: filled ? "\(icon).fill" : icon)
                .font(.system(size: 13 * fontScale))
                .foregroundStyle(filled && icon == "star" ? .yellow : .secondary)
                .padding(3)
                // Dense row: expand hit without inflating the 18pt trailing strip
                // (full 40×40 would collide with neighbors — skill allows shrink).
                .pmHitTarget(extra: 6)
        }
        .buttonStyle(PressScaleButtonStyle())
        .help(icon == "star" ? (filled ? "Unstar" : "Star")
              : icon == "archivebox" ? "Archive"
              : icon == "clock" ? "Snooze"
              : "Trash")
        .accessibilityLabel(icon == "star" ? (filled ? "Unstar" : "Star")
                            : icon == "archivebox" ? "Archive"
                            : icon == "clock" ? "Snooze"
                            : "Trash")
    }

    private var relativeFormat: Date.FormatStyle {
        thread.lastDate.threadListFormat
    }
}

/// Notion Mail-style categories popover: contains / does-not-contain mode,
/// a 2×2 grid of tappable category pills (all visible — no horizontal scroll),
/// and a clear action.
struct CategoriesPopover: View {
    @Environment(MailStore.self) var store

    private var filter: Binding<CategoryFilter> {
        Binding(get: { store.chips.category }, set: { store.chips.category = $0 })
    }

    /// Stable display order for the four Gmail categories.
    private static let categoryOrder = [
        "CATEGORY_PROMOTIONS",
        "CATEGORY_SOCIAL",
        "CATEGORY_UPDATES",
        "CATEGORY_FORUMS",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Categories")
                    .font(.system(size: 12, weight: .semibold))
                Menu(filter.wrappedValue.exclude ? "do not contain" : "contain") {
                    Button("do not contain") { filter.wrappedValue.exclude = true }
                    Button("contain") { filter.wrappedValue.exclude = false }
                }
                .menuStyle(.borderlessButton).fixedSize()
                .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
            }

            // 2×2 grid — every category is one click away, no chip strip to scroll.
            LazyVGrid(columns: [
                GridItem(.flexible(), spacing: 6),
                GridItem(.flexible(), spacing: 6),
            ], spacing: 6) {
                ForEach(Self.categoryOrder, id: \.self) { cat in
                    categoryPill(cat)
                }
            }

            Divider()

            Button {
                filter.wrappedValue.show = []
                filter.wrappedValue.hide = []
            } label: {
                Label("Clear filter", systemImage: "xmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .frame(width: 260)
    }

    private func categoryPill(_ cat: String) -> some View {
        let on = filter.wrappedValue.categories.contains(cat)
        let name = CategoryFilter.names[cat] ?? cat
        return Button {
            if on { filter.wrappedValue.categories.remove(cat) }
            else { filter.wrappedValue.categories.insert(cat) }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(Color.category(cat)).frame(width: 8, height: 8)
                Text(name)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                if on {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.notionAccent)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(on ? Color.category(cat).opacity(0.16)
                             : Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(on ? Color.category(cat).opacity(0.45)
                                     : Color.primary.opacity(0.08),
                                  lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .help(on
              ? "Stop \(filter.wrappedValue.exclude ? "excluding" : "requiring") \(name)"
              : "\(filter.wrappedValue.exclude ? "Exclude" : "Require") \(name)")
    }
}
