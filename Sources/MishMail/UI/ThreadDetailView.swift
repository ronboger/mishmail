import AppKit
import GRDB
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Disarms auto-pin on trackpad scroll. Offset observation (macOS 15+) is
/// preferred; scroll-wheel monitor covers macOS 14 and single-message threads
/// where `scrollPosition` id never changes.
private final class InlineScrollDisarmGate {
    var onUserScroll: (() -> Void)?
    private var wheelMonitor: Any?

    func setWheelArmed(_ armed: Bool) {
        if armed {
            guard wheelMonitor == nil else { return }
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                if abs(event.scrollingDeltaY) > 0.5 || abs(event.scrollingDeltaX) > 0.5 {
                    DispatchQueue.main.async { self?.onUserScroll?() }
                }
                return event
            }
        } else if let monitor = wheelMonitor {
            NSEvent.removeMonitor(monitor)
            wheelMonitor = nil
        }
    }

    deinit {
        if let monitor = wheelMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

/// Scroll anchor for `.scrollPosition(id:)`, held outside plain `@State`.
/// The binding's setter fires every time a message card crosses the top of
/// the viewport while the user scrolls. As `@State`, each of those writes
/// invalidated the entire (eager) thread body — on a thread with many replies
/// that re-diffed every message card per crossing and made scrolling stutter.
/// As an `@Observable` box, user-scroll writes only touch the scroll-position
/// machinery that reads it; programmatic moves also go through
/// `ScrollViewProxy.scrollTo` explicitly.
@Observable
private final class ThreadScrollAnchor {
    var id: String?

    init(id: String? = nil) {
        self.id = id
    }
}

struct ThreadDetailView: View {
    @Environment(MailStore.self) var store
    @AppStorage("fontScale") private var fontScale = 1.0
    let thread: MailThread
    let compactMode: Bool
    /// Full-app conversation (⌘↩) — back control exits focus, not the thread.
    var focusMode: Bool = false
    /// Left column of side-by-side compose (⇧⌘↩): back control exits split,
    /// and prev/next hide (selection is decoupled from this conversation).
    var inlineDockVisible: Bool
    var splitMode: Bool = false
    let onBack: () -> Void
    let onReply: (Message) -> Void
    /// The conversation is drawn in its final place. Fires once per mount.
    let onPlaced: () -> Void
    /// Owned by the host: the toolbar is declared outside `.id(thread.id)`.
    let toolbarModel: ThreadToolbarModel

    @State private var messages: [Message] = [] {
        // Every mutation (assign, subscript write, animated merge) lands here,
        // so the draft/sent split below can never go stale.
        didSet {
            messageRoles = ThreadMessageRoles(messages: messages)
            toolbarModel.publish(threadId: thread.id, messages: messages)
            summaryFingerprint = ThreadSummaryPolicy.fingerprint(subject: thread.subject, messages: messages)
            summaryEligible = ThreadSummaryPolicy.isWorthSummarizing(messages)
        }
    }
    /// Draft vs sent split of `messages`, derived once per change instead of
    /// re-splitting every message's `labelIds` on each body pass (the ForEach,
    /// the banner, and the expand seed all read it).
    @State private var messageRoles = ThreadMessageRoles(messages: [])
    @State private var attachmentsByMessageId: [String: [AttachmentRow]] = [:]
    /// Off-main quote-trail + assembled HTML from `ThreadDetailRepository`.
    @State private var bodyPrepByMessageId: [String: MessageHTMLPrep] = [:]
    @State private var threadAttachments: [(message: Message, attachment: AttachmentRow)] = []
    @State private var scrollAnchor = ThreadScrollAnchor()
    /// Keeps the card being read in place while cards around it resize.
    @State private var scrollHold = ThreadScrollHold()
    /// Space below the open card is only needed once the user opens one: that
    /// can close a tall card above it. On a fresh open the space would push
    /// the conversation off the top and leave a short reply over a blank pane.
    @State private var reservesReadingSpace = false
    /// Set while the first body of a fresh open has no height yet. The
    /// conversation is drawn once, in its final place, instead of being drawn
    /// around a guess and then moved.
    @State private var placingMessageId: String?
    private static let placingTimeout: UInt64 = 300_000_000
    /// The opening scroll ran. It needs laid-out cards, so it comes one frame
    /// after the first one.
    @State private var openingScrollDone = false
    @State private var aiSummary: String?
    /// Identifies the running summary so a late stream cannot write into
    /// the next thread after the user moves on.
    @State private var summaryRequestId: UUID?
    @State private var summaryTask: Task<Void, Never>?
    @State private var summaryFingerprint = ""
    @State private var summaryEligible = false
    @State private var summarySourceFingerprint = ""
    private var summarizing: Bool { summaryRequestId != nil }
    @State private var summaryError: String?
    @State private var showingSummary = false
    @AppStorage(ThreadSummaryPolicy.autoSummarizeKey) private var autoSummarizeLocal = false
    /// Completed summaries are cached locally and carry their source fingerprint.
    @State private var persistedSummary: ThreadSummaryRow?
    /// Session opt-in: Load images for every card in this thread.
    @State private var loadRemoteImagesForThread = false
    /// Message ids we already tried to hydrate — avoids re-querying forever
    /// for genuinely empty bodies (`needsBodyLoad` stays true).
    @State private var bodyLoadAttempted: Set<String> = []
    /// Session-only HTML with `cid:` rewritten to `data:` (not persisted).
    @State private var cidInlinedHTMLById: [String: String] = [:]
    /// Quote trail + assembled documents for `cidInlinedHTMLById`, built off
    /// the main actor. Always written in the same main-actor turn as the
    /// inlined HTML, so a card never sees one without the other. Kept apart
    /// from `bodyPrepByMessageId` because refresh / hydration overwrite that
    /// map with DB-HTML prep that still carries unresolved `cid:` refs.
    /// `htmlBytes` here is the *pre-inline* size (see `cidInlinedPrep`).
    @State private var cidPrepByMessageId: [String: MessageHTMLPrep] = [:]
    /// Avoid re-fetching the same message for Content-ID recovery every expand.
    @State private var cidResolveAttempted: Set<String> = []
    /// Avoid re-fetching the same message for missing-attachment recovery every expand.
    @State private var attachmentRecoverAttempted: Set<String> = []
    /// Open message cards (live HTML body renderers). The reading pane keeps
    /// this to one id (`MessageExpandPolicy.single`); side-by-side compose
    /// also allows readers to open older cards on demand.
    @State private var expandedMessageIds: Set<String> = []
    /// Reading position to restore when inline compose closes.
    @State private var inlineScrollRestore: InlineScrollRestore = .unset
    @State private var autoPinInlineScroll = false
    @State private var settledPinRequest: UUID?
    @State private var pinnedComposeRequestId: UUID?
    @State private var scrollWrite: UUID?
    @State private var pinnedScrollOffsetY: CGFloat?
    @State private var scrollDisarmGate = InlineScrollDisarmGate()
    @State private var refreshTask: Task<Void, Never>?
    /// Prepares the card the user clicked; a later click replaces it.
    @State private var openingTask: Task<Void, Never>?
    @State private var detailLoadGeneration = 0
    /// Content revision this pane's messages were built from, so a change to
    /// some *other* conversation never triggers a reload here.
    @State private var seenContentRevision: ThreadContentRevision?
    /// Arm neighbor HTML pre-render once per open after the body first settles.
    @State private var neighborPrerenderArmed = false
    /// Message whose Gmail-style Unsubscribe confirm is showing.
    @State private var unsubscribeTarget: Message?
    /// Sender block confirmation target; blocking moves matching threads to
    /// Spam, so it should never be a one-click destructive menu item.
    private struct BlockTarget {
        let email: String
        let thread: MailThread?
    }
    @State private var blockTarget: BlockTarget?
    /// Message ids we already tried to backfill List-Unsubscribe for.
    @State private var unsubscribeRefreshAttempted: Set<String> = []

    /// `.id(thread.id)` remounts this view for every conversation, so `@State`
    /// starts empty and `.task` cannot run until *after* the first body
    /// evaluation — the pane would paint blank for a frame no matter how fast
    /// the payload arrives. Seeding here puts the conversation in that first
    /// frame whenever the caller already had it.
    init(thread: MailThread,
         compactMode: Bool,
         focusMode: Bool = false,
         splitMode: Bool = false,
         inlineDockVisible: Bool = false,
         initialPayload: ThreadDetailPayload? = nil,
         toolbarModel: ThreadToolbarModel,
         onBack: @escaping () -> Void,
         onReply: @escaping (Message) -> Void,
         onPlaced: @escaping () -> Void = {}) {
        self.onPlaced = onPlaced
        self.toolbarModel = toolbarModel
        self.thread = thread
        self.compactMode = compactMode
        self.focusMode = focusMode
        self.splitMode = splitMode
        self.inlineDockVisible = inlineDockVisible
        self.onBack = onBack
        self.onReply = onReply
        guard let initialPayload else { return }
        _messages = State(initialValue: initialPayload.messages)
        let roles = ThreadMessageRoles(messages: initialPayload.messages)
        _messageRoles = State(initialValue: roles)
        _expandedMessageIds = State(initialValue: MessageExpandPolicy.initialExpandedIds(
            lastNonDraftId: roles.lastNonDraftId))
        _placingMessageId = State(initialValue: Self.messageToPlace(
            in: initialPayload, roles: roles))
        _summaryFingerprint = State(initialValue: ThreadSummaryPolicy.fingerprint(
            subject: thread.subject, messages: initialPayload.messages))
        _summaryEligible = State(initialValue: ThreadSummaryPolicy.isWorthSummarizing(initialPayload.messages))
        _attachmentsByMessageId = State(
            initialValue: initialPayload.attachmentsByMessageId)
        _bodyPrepByMessageId = State(
            initialValue: initialPayload.bodyPrepByMessageId)
        _threadAttachments = State(
            initialValue: ThreadRefresh.threadAttachments(in: initialPayload))
        _scrollAnchor = State(
            initialValue: ThreadScrollAnchor(
                id: ThreadRefresh.initialScrolledMessageId(
                    in: initialPayload.messages)))
        _bodyLoadAttempted = State(
            initialValue: Set(ThreadRefresh.initialBodyLoadSeedIds(
                in: initialPayload.messages)))
    }

    var body: some View {
        GeometryReader { viewport in
            conversation(viewportHeight: viewport.size.height)
        }
        .onChange(of: isPlaced, initial: true) { _, placed in
            if placed { onPlaced() }
        }
    }

    /// The next conversation is up before this one goes, and its own
    /// pre-renders must survive.
    private func cancelOwnPrerenders() {
        guard store.openedThreadId == nil || store.openedThreadId == thread.id else { return }
        HTMLBodyNeighborPrerender.cancel()
    }

    private var isPlaced: Bool { openingScrollDone && placingMessageId == nil }

    private func conversation(viewportHeight: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Message cards are cheap while collapsed and only expanded cards
                // mount WKWebView. An eager stack avoids LazyVStack's geometry
                // cache repeatedly invalidating around dynamically sized WebViews.
                ReadingReserveLayout(viewportHeight: viewportHeight) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                        .font(.system(size: 19 * fontScale, weight: .semibold))
                        .textSelection(.enabled)
                        .padding(.horizontal)
                        .accessibilityIdentifier("threadSubject")
                        .id(ComposePlacement.threadTopScrollId)

                    threadMetaRow
                        .task(id: summaryFingerprint) {
                            if summarySourceFingerprint != summaryFingerprint {
                                cancelSummary()
                                aiSummary = nil
                                summaryError = nil
                            }
                            await loadPersistedSummary()
                            guard !Task.isCancelled, !summarizing,
                                  let resolved = LLMTaskRunner.resolve(.summaries),
                                  ThreadSummaryPolicy.shouldAutoSummarize(
                                    messages: messages, config: resolved.config, model: resolved.model,
                                    enabled: autoSummarizeLocal),
                                  persistedSummary.map({ !ThreadSummaryPolicy.isCurrent($0, fingerprint: summaryFingerprint) }) ?? true
                            else { return }
                            summarizeThread(quiet: true)
                        }

                    // Slim cue for long threads only: on short threads the draft
                    // card is already in the first viewport, so a second orange
                    // affordance is noise. Continues the newest draft.
                    if showDraftBanner {
                        Button {
                            store.editDraft(inThread: thread)
                        } label: {
                            HStack(spacing: 8) {
                                Text("Draft")
                                    .font(.system(size: 11 * fontScale, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange, in: Capsule())
                                Text("Unsent reply in this conversation")
                                    .font(.system(size: 12.5 * fontScale))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text("Continue")
                                    .font(.system(size: 12.5 * fontScale, weight: .medium))
                                    .foregroundStyle(Color.notionAccent)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10 * fontScale, weight: .semibold))
                                    .foregroundStyle(Color.notionAccent)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: PMRadius.md)
                                    .fill(Color.orange.opacity(0.10))
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: PMRadius.md)
                                    .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
                            }
                            .contentShape(RoundedRectangle(cornerRadius: PMRadius.md))
                        }
                        .buttonStyle(.plain)
                        .help("Continue editing the unsent draft")
                        .padding(.horizontal)
                    }

                    ForEach(messages) { message in
                        if messageRoles.isLiveDraft(message.id) {
                            // Live unsent drafts only — DRAFT+TRASH (discarded)
                            // keeps ordinary MessageCard chrome so Trash still
                            // shows content for discarded-compose threads.
                            // The card steps aside while its own compose editor
                            // is open, and returns when compose closes.
                            if !ComposingDraftVisibility.hidesDraftCard(
                                messageId: message.id,
                                composingDraftIds: store.composingDraftMessageIds) {
                                DraftMessageCard(
                                    message: message,
                                    onNeedBody: { loadBodyIfNeeded(id: message.id) })
                                    .padding(.horizontal)
                                    .background(ThreadScrollMarker(
                                        messageId: message.id, hold: scrollHold))
                                    .id(message.id)
                            }
                        } else {
                            messageCard(for: message,
                                        lastNonDraftId: messageRoles.lastNonDraftId,
                                        proxy: proxy)
                        }
                    }

                }
                .scrollTargetLayout()
                .padding(.vertical)
                .opacity(placingMessageId == nil ? 1 : 0)
                }
            }
            // Stable top anchor for reading; inline reply uses one-shot bottom
            // scrollTo so dismiss does not flip anchors and jump the thread.
            .scrollPosition(id: scrollAnchorBinding, anchor: .top)
            .modifier(ScrollOffsetDisarmModifier(armed: autoPinInlineScroll && inlineComposeActive) { oldY, newY in
                noteScrollOffsetChange(from: oldY, to: newY)
            })
            .task(id: placingMessageId) {
                guard placingMessageId != nil else { return }
                try? await Task.sleep(nanoseconds: Self.placingTimeout)
                if !Task.isCancelled { placingMessageId = nil }
            }
            .task(id: thread.id) {
                detailLoadGeneration &+= 1
                let loadGeneration = detailLoadGeneration
                // Seed before the load: anything that lands after this point
                // is a real change and must refresh, anything already folded
                // into this payload must not.
                seenContentRevision = store.contentRevision(of: thread.id)
                bodyLoadAttempted = []
                cidInlinedHTMLById = [:]
                cidPrepByMessageId = [:]
                cidResolveAttempted = []
                loadRemoteImagesForThread = false
                reservesReadingSpace = false
                neighborPrerenderArmed = false
                unsubscribeTarget = nil
                blockTarget = nil
                unsubscribeRefreshAttempted = []
                // Cancel any in-flight neighbor paints from the previous open.
                HTMLBodyNeighborPrerender.cancel()
                // Did `init` already seed from the mirror? When this is 1 the
                // first rendered frame already showed the conversation; when
                // it is 0 the pane painted empty until this task ran.
                let preseeded = messages.isEmpty ? 0 : 1
                let readyInterval = PerfMetrics.begin(
                    .openReady, meta: "thread=\(thread.id) preseeded=\(preseeded)")
                // Paint from the main-actor mirror when the payload is already
                // known — no `await`, so the pane lands in the same frame as
                // the row removal. This is the common case on the advance path
                // (the neighbour was warmed by `scheduleNeighborPrefetch`), and
                // it is the whole point: going to the repository costs a
                // round-trip whose return hop waits on the SwiftUI work the
                // delete just queued, which measured 176–209 ms.
                if let warm = store.warmThreadDetail(threadId: thread.id) {
                    applyDetailPayload(warm, proxy: proxy)
                    readyInterval.end(extraMeta: "warm n=\(warm.messages.count)")
                } else {
                    let load = await store.threadDetailPayload(threadId: thread.id)
                    guard !Task.isCancelled else {
                        readyInterval.end(extraMeta: "cancelled")
                        return
                    }
                    if loadGeneration == detailLoadGeneration,
                       splitMode || store.openedThreadId == thread.id {
                        applyDetailPayload(load.payload, proxy: proxy)
                        readyInterval.end(
                            extraMeta: "\(load.cacheHit ? "cache_hit" : "cache_miss")"
                                + " n=\(load.payload.messages.count)")
                    } else {
                        readyInterval.end(extraMeta: "superseded")
                    }
                }
                // Dwell before auto mark-read so j/k / scroll-select through the
                // inbox does not clear every unread badge. Archive (`e`) marks
                // read immediately in MailStore.archive; `.task(id:)` cancels
                // this sleep when selection leaves.
                guard thread.isUnread else { return }
                do {
                    try await Task.sleep(nanoseconds: MarkReadOnOpen.dwellNanoseconds)
                } catch {
                    return
                }
                // Require a live list row — never fall back to the captured
                // `thread` snapshot. After archive of the last visible row,
                // selection can still point here while the row is gone; using
                // the stale model would re-save inInbox=true via setRead.
                let liveThread = store.threads.first(where: { $0.id == thread.id })
                guard MarkReadOnOpen.shouldMarkRead(
                    selectedId: store.selectedThreadId,
                    threadId: thread.id,
                    liveIsUnread: liveThread?.isUnread),
                      let liveThread else { return }
                store.setRead(liveThread, read: true)
            }
            // Some thread's message rows changed (sync, draft discard, send…).
            // Refresh in place — a discarded draft's card disappears without
            // navigating away — but only when it was *this* thread: a sync
            // touching other conversations must not disturb what we're reading.
            // Scroll anchor and summary stay put.
            .onChange(of: store.threadContentToken) {
                let revision = store.contentRevision(of: thread.id)
                guard revision != seenContentRevision else { return }
                seenContentRevision = revision
                refreshMessages(proxy: proxy)
            }
            // Suppression changes no content revision (it is applied to the
            // payload on the way out, not cached), so it needs its own nudge.
            // The reload behind it is a cache hit.
            .onChange(of: store.suppressedDraftMessageIds) {
                refreshMessages(proxy: proxy)
            }
            // The banner and the draft card come and go above or beside what is
            // being read. This runs before the layout pass that moves it.
            .onChange(of: showDraftBanner) {
                guard !inlineComposeActive, scrollWrite == nil else { return }
                scrollHold.holdTopVisible()
            }
            .onChange(of: inlineComposeActive) { _, active in
                if active {
                    beginInlineComposeScroll(proxy: proxy)
                } else {
                    endInlineComposeScroll(proxy: proxy)
                }
            }
            .onChange(of: store.composeRequest?.id) { oldId, newId in
                guard inlineComposeActive, let newId, oldId != nil else { return }
                guard autoPinInlineScroll else { return }
                guard newId != pinnedComposeRequestId else { return }
                pinnedComposeRequestId = newId
                scrollInlineComposeTarget(proxy, releaseTopPin: false)
            }
            .onChange(of: autoPinInlineScroll) { _, armed in
                scrollDisarmGate.onUserScroll = { disarmAutoPin() }
                scrollDisarmGate.setWheelArmed(armed && inlineComposeActive)
            }
            .onAppear {
                // `init` seeds `messages` without running its `didSet`.
                toolbarModel.publish(threadId: thread.id, messages: messages)
                toolbarModel.install(
                    .init(copyMarkdown: { copyThreadAsMarkdown() },
                          saveMarkdown: { saveThreadAsMarkdown() },
                          unsubscribe: { unsubscribeTarget = $0 },
                          confirmBlock: { email, thread in
                              blockTarget = BlockTarget(email: email, thread: thread)
                          }),
                    threadId: thread.id)
            }
            .onDisappear {
                toolbarModel.uninstall(threadId: thread.id)
                cancelSummary()
                disarmAutoPin()
                scrollWrite = nil
                scrollHold.release()
                scrollDisarmGate.setWheelArmed(false)
                detailLoadGeneration &+= 1
                refreshTask?.cancel()
                refreshTask = nil
                openingTask?.cancel()
                neighborPrerenderArmed = false
                cancelOwnPrerenders()
            }
            .alert(
                unsubscribeTarget.map {
                    ListUnsubscribe.confirmationTitle(fromHeader: $0.fromHeader)
                } ?? "Unsubscribe?",
                isPresented: Binding(
                    get: { unsubscribeTarget != nil },
                    set: { if !$0 { unsubscribeTarget = nil } })
            ) {
                Button("Unsubscribe") {
                    if let msg = unsubscribeTarget {
                        store.unsubscribe(from: msg)
                    }
                    unsubscribeTarget = nil
                }
                Button("Cancel", role: .cancel) {
                    unsubscribeTarget = nil
                }
            } message: {
                if let msg = unsubscribeTarget,
                   let action = ListUnsubscribe.offer(from: msg)?.preferredAction {
                    Text(ListUnsubscribe.confirmationDetail(for: action))
                }
            }
            .confirmationDialog(
                "Block sender?",
                isPresented: Binding(
                    get: { blockTarget != nil },
                    set: { if !$0 { blockTarget = nil } }),
                presenting: blockTarget
            ) { target in
                Button("Block Sender", role: .destructive) {
                    if let thread = target.thread {
                        store.blockThreadSender(thread)
                    } else {
                        store.blockSender(target.email)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { target in
                Text("New threads from \(target.email) will move to Spam.")
            }
        }
    }

    /// User-scroll writes land here (not in a `@State`), so a fling through a
    /// long thread never invalidates the whole body. The disarm check that
    /// used to live in `.onChange(of: scrolledMessageId)` runs in the setter,
    /// deferred a turn (like `onChange` was) so the `@State` write never lands
    /// inside the scroll machinery's own update.
    private var scrollAnchorBinding: Binding<String?> {
        Binding(
            get: { scrollAnchor.id },
            set: { newValue in
                let changed = newValue != scrollAnchor.id
                scrollAnchor.id = newValue
                guard changed, autoPinInlineScroll, inlineComposeActive else { return }
                DispatchQueue.main.async {
                    guard inlineComposeActive, autoPinInlineScroll,
                          scrollWrite == nil else { return }
                    disarmAutoPin()
                }
            })
    }

    /// Programmatic anchor move: record it and scroll explicitly next turn,
    /// after the freshly assigned `messages` have produced rows to target.
    /// (`scrollAnchor` writes alone no longer re-render anything, so the old
    /// binding-driven post-layout anchoring must be an explicit `scrollTo`.)
    private func applyScrollAnchor(_ id: String?, proxy: ScrollViewProxy, write: UUID? = nil) {
        scrollAnchor.id = id
        scrollHold.release()
        guard let id else {
            openingScrollDone = true
            return
        }
        DispatchQueue.main.async {
            openingScrollDone = true
            if let write, scrollWrite != write { return }
            var t = Transaction()
            t.animation = nil
            // A hold taken since the request would undo this move.
            scrollHold.release()
            withTransaction(t) {
                proxy.scrollTo(id, anchor: .top)
            }
            // The scroll stops at the end of the content, so a short message
            // keeps the conversation above it in view. A long one still has to
            // reach the top when its body reports its height.
            scrollHold.holdAtTop(id)
        }
    }

    private static func messageToPlace(in payload: ThreadDetailPayload,
                                       roles: ThreadMessageRoles) -> String? {
        let newest = payload.messages.first { $0.id == roles.lastNonDraftId }
        return HTMLBodyRenderPolicy.messageToPlace(
            newest: newest,
            prep: newest.flatMap { payload.bodyPrepByMessageId[$0.id] },
            hasKnownHeight: HTMLBodyHeightCacheStore.hasHeight)
    }

    private enum InlineScrollRestore: Equatable {
        case unset
        case threadTop
        case message(ThreadScrollHold.Position)
    }

    private struct ScrollOffsetDisarmModifier: ViewModifier {
        let armed: Bool
        let onOffset: (CGFloat, CGFloat) -> Void

        func body(content: Content) -> some View {
            if #available(macOS 15.0, *) {
                content.onScrollGeometryChange(for: CGFloat?.self) { geo in
                    armed ? geo.contentOffset.y : nil
                } action: { oldY, newY in
                    if let oldY, let newY { onOffset(oldY, newY) }
                }
            } else {
                content
            }
        }
    }


    /// Split out of `body`: the full MessageCard initializer inside the
    /// thread ForEach is too much for the type checker in one expression.
    private func messageCard(for message: Message, lastNonDraftId: String?, proxy: ScrollViewProxy) -> some View {
        MessageCard(message: message,
                    isLast: message.id == lastNonDraftId,
                    attachments: attachmentsByMessageId[message.id] ?? [],
                    bodyPrep: bodyPrepByMessageId[message.id],
                    cidInlinedHTML: cidInlinedHTMLById[message.id],
                    cidPrep: cidPrepByMessageId[message.id],
                    expandPolicy: messageExpandPolicy,
                    expandedMessageIds: $expandedMessageIds,
                    loadImagesForThread: $loadRemoteImagesForThread,
                    onWillToggle: {
                        reservesReadingSpace = true
                        scrollHold.hold(message.id)
                    },
                    onPrepareOpen: { prepareToOpen(message.id, then: $0) },
                    onReply: { onReply(message) },
                    onBlockSender: { email in
                        blockTarget = BlockTarget(email: email, thread: nil)
                    },
                    onNeedBody: { loadBodyIfNeeded(id: message.id) },
                    onBodyRevealed: {
                        if placingMessageId == message.id { placingMessageId = nil }
                    },
                    onBodySettled: {
                        armNeighborPrerenderIfNeeded()
                        guard inlineComposeActive, autoPinInlineScroll,
                              let request = store.composeRequest, settledPinRequest != request.id,
                              ComposePlacement.scrollTargetId(replyTo: request.replyTo, messages: messages) == message.id
                        else { return }
                        settledPinRequest = request.id
                        scrollInlineComposeTarget(proxy, releaseTopPin: false)
                    },
                    onUnsubscribe: { unsubscribeTarget = message },
                    onNeedUnsubscribeHeaders: {
                        Task { await refreshUnsubscribeHeaders(message) }
                    })
            .padding(.horizontal)
            .background(ThreadScrollMarker(messageId: message.id, hold: scrollHold))
            .id(message.id)
            .alignmentGuide(message.id == readingReserveMessageId
                            ? .readingTop : .noReadingTop) { $0[.top] }
    }

    /// The open message whose top must stay reachable while its body loads.
    /// One id only: a stack averages explicit guides, so two would point at
    /// neither card. Short plain-text mail keeps its natural height. A body
    /// still on its way counts too: without the space the closing card pulls
    /// the scroll range in, and the clicked one jumps until the body lands.
    private var readingReserveMessageId: String? {
        guard reservesReadingSpace, messages.count > 1,
              !inlineComposeActive else { return nil }
        return messages.last {
            expandedMessageIds.contains($0.id)
                && ($0.bodyHTML?.isEmpty == false || Self.needsBodyLoad($0))
        }?.id
    }

    private var inlineComposeActive: Bool {
        guard inlineDockVisible, let req = store.composeRequest,
              req.presentation == .inline,
              !store.composeMinimized,
              req.boundThreadId == thread.id else { return false }
        return true
    }

    private func disarmAutoPin() {
        guard autoPinInlineScroll else { return }
        autoPinInlineScroll = false
        pinnedScrollOffsetY = nil
        scrollWrite = nil
    }

    private func noteScrollOffsetChange(from oldY: CGFloat, to newY: CGFloat) {
        if scrollWrite != nil {
            pinnedScrollOffsetY = newY
            return
        }
        guard inlineComposeActive, autoPinInlineScroll else { return }
        if let pinned = pinnedScrollOffsetY, abs(newY - pinned) < 2 {
            return
        }
        if abs(newY - oldY) < 0.5 { return }
        disarmAutoPin()
    }

    private func beginInlineComposeScroll(proxy: ScrollViewProxy) {
        guard let requestID = store.composeRequest?.id, pinnedComposeRequestId != requestID else { return }
        if inlineScrollRestore == .unset {
            if let position = scrollHold.topVisiblePosition() {
                inlineScrollRestore = .message(position)
            } else if let id = scrollAnchor.id {
                inlineScrollRestore = .message(.init(messageId: id, offsetY: 0))
            } else {
                inlineScrollRestore = .threadTop
            }
        }
        autoPinInlineScroll = true
        pinnedComposeRequestId = requestID
        pinnedScrollOffsetY = nil
        scrollInlineComposeTarget(proxy, releaseTopPin: true)
    }

    private func endInlineComposeScroll(proxy: ScrollViewProxy) {
        let restore = inlineScrollRestore
        inlineScrollRestore = .unset
        autoPinInlineScroll = false
        pinnedComposeRequestId = nil
        pinnedScrollOffsetY = nil
        let write = UUID()
        scrollWrite = write
        var t = Transaction()
        t.animation = nil
        withTransaction(t) {
            switch restore {
            case .unset:
                scrollWrite = nil
            case .threadTop:
                scrollAnchor.id = nil
                DispatchQueue.main.async {
                    guard scrollWrite == write else { return }
                    var inner = Transaction()
                    inner.animation = nil
                    // A hold taken since the request would undo this move.
                    scrollHold.release()
                    withTransaction(inner) {
                        proxy.scrollTo(ComposePlacement.threadTopScrollId, anchor: .top)
                    }
                    DispatchQueue.main.async { if scrollWrite == write { scrollWrite = nil } }
                }
            case .message(let position):
                // Next turn: the closing compose gives its height back first.
                DispatchQueue.main.async {
                    guard scrollWrite == write else { return }
                    if !scrollHold.hold(at: position) {
                        proxy.scrollTo(position.messageId, anchor: .top)
                    }
                    DispatchQueue.main.async { if scrollWrite == write { scrollWrite = nil } }
                }
            }
        }
    }

    private func scrollInlineComposeTarget(_ proxy: ScrollViewProxy,
                                           releaseTopPin: Bool) {
        guard autoPinInlineScroll || releaseTopPin else { return }
        let target = ComposePlacement.scrollTargetId(
            replyTo: store.composeRequest?.replyTo,
            messages: messages)
        guard let target else { return }
        let write = UUID()
        scrollWrite = write
        scrollHold.release()
        var t = Transaction()
        t.animation = nil
        withTransaction(t) {
            if releaseTopPin { scrollAnchor.id = nil }
            DispatchQueue.main.async {
                guard scrollWrite == write else { return }
                var inner = Transaction()
                inner.animation = nil
                // A hold taken since the request would undo this move.
                scrollHold.release()
                withTransaction(inner) {
                    proxy.scrollTo(target, anchor: .bottom)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    if scrollWrite == write { scrollWrite = nil }
                }
            }
        }
    }

    /// Re-query this thread's rows and merge into the visible list, keeping
    /// already-hydrated bodies so open cards don't collapse back to
    /// "Loading…". No-op when nothing about the thread changed.
    private func refreshMessages(proxy: ScrollViewProxy) {
        detailLoadGeneration &+= 1
        let loadGeneration = detailLoadGeneration
        refreshTask?.cancel()
        refreshTask = Task {
            // No forceReload: the revision carried by the request is the source
            // of truth now. A real content change misses and re-reads; a
            // suppression-only refresh hits the warm entry.
            let load = await store.threadDetailPayload(threadId: thread.id)
            guard !Task.isCancelled,
                  loadGeneration == detailLoadGeneration,
                  splitMode || store.openedThreadId == thread.id else { return }
            // Superseded initial .task leaves messages empty; when merge is
            // the first population, apply the same anchor/seed as open.
            let wasEmpty = messages.isEmpty
            // Capture before merge so "new" means arrived-this-refresh, not
            // "user collapsed" (which would re-open on every sync).
            let merged = ThreadRefresh.merge(
                current: messages, fresh: load.payload.messages)
            attachmentsByMessageId = load.payload.attachmentsByMessageId
            // Keep prep for bodies we already hydrated that the fresh payload
            // may have as header-only; overlay with any newly computed prep.
            var mergedPrep = bodyPrepByMessageId
            for (id, prep) in load.payload.bodyPrepByMessageId {
                mergedPrep[id] = prep
            }
            bodyPrepByMessageId = mergedPrep
            threadAttachments = merged.flatMap { msg in
                (attachmentsByMessageId[msg.id] ?? []).map {
                    (message: msg, attachment: $0)
                }
            }
            // Cheap display comparison: a full `!=` walked every hydrated
            // body (multi-MB HTML) on the main actor per sync refresh.
            guard !ThreadRefresh.isDisplayEquivalent(merged, messages) else { return }
            // An active hold already names the right card (a click just before
            // this landed); an inline reply pins its own target.
            if !wasEmpty, !scrollHold.isHolding, scrollWrite == nil,
               !(inlineComposeActive && autoPinInlineScroll) {
                scrollHold.holdTopVisible()
            }
            messages = merged
            backfillUnsubscribeHeaders()
            if wasEmpty {
                bodyLoadAttempted.formUnion(
                    ThreadRefresh.initialBodyLoadSeedIds(in: merged))
                applyScrollAnchor(
                    ThreadRefresh.initialScrolledMessageId(in: merged),
                    proxy: proxy)
                // First population via refresh (initial .task was superseded):
                // open the policy default set, same as applyDetailPayload.
                seedExpandedMessagesIfNeeded()
            } else {
                // Drop ids that left the thread (send/discard renumber).
                let live = Set(messageRoles.nonDraftIds)
                expandedMessageIds = expandedMessageIds.intersection(live)
            }
        }
    }

    /// True when a reading-pane message still needs a body fetch.
    static func needsBodyLoad(_ message: Message) -> Bool {
        ThreadRefresh.needsBodyLoad(message)
    }

    /// Banner only when the draft card is likely below the first viewport
    /// (≥4 messages) and that draft isn't already open in compose. Shorter
    /// threads already show the draft card on screen.
    private var showDraftBanner: Bool {
        ComposingDraftVisibility.showsDraftBanner(
            liveDraftIds: messageRoles.liveDraftIds,
            messageCount: messages.count,
            composingDraftIds: store.composingDraftMessageIds)
    }

    /// Split compose lets the reader expand additional cards independently.
    private var messageExpandPolicy: MessageExpandPolicy {
        splitMode ? .multiple : .single
    }

    /// Seed open cards for the active policy and hydrate each body.
    ///
    private func seedExpandedMessagesIfNeeded() {
        if expandedMessageIds.isEmpty {
            expandedMessageIds = MessageExpandPolicy.initialExpandedIds(
                lastNonDraftId: messageRoles.lastNonDraftId)
        }
        for id in expandedMessageIds {
            loadBodyIfNeeded(id: id)
        }
    }

    /// Load and paint the body of a closed card, then open it. The pane keeps
    /// its layout until then, so the card opens at its final height.
    private func prepareToOpen(_ id: String, then open: @escaping () -> Void) {
        openingTask?.cancel()
        openingTask = nil
        if let message = messages.first(where: { $0.id == id }),
           !Self.needsBodyLoad(message), HTMLBodyPreparation.isReady(bodyRequest(id: id)) {
            return open()
        }
        openingTask = Task {
            await HTMLBodyPreparationLimit.run {
                await loadBodyIfNeeded(id: id)?.value
                guard !Task.isCancelled else { return }
                await HTMLBodyPreparation.prepare(bodyRequest(id: id))
            }
            guard !Task.isCancelled else { return }
            open()
        }
    }

    private func bodyRequest(id: String) -> HTMLBodyRequest? {
        guard let message = messages.first(where: { $0.id == id }) else { return nil }
        return .opening(
            message, prep: bodyPrepByMessageId[id],
            inlinedHTML: cidInlinedHTMLById[id], inlinedPrep: cidPrepByMessageId[id],
            allowRemoteImages: store.allowsRemoteImages(
                message, threadOptIn: loadRemoteImagesForThread),
            fontScale: fontScale)
    }

    /// Hydrate one message's body into `messages` when the user expands it.
    /// Returns the running load, if this call started one.
    @discardableResult
    private func loadBodyIfNeeded(id: String) -> Task<Void, Never>? {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return nil }
        guard Self.needsBodyLoad(messages[idx]) else {
            // Body already present (newest message, cache hit) — still try CID
            // and missing-attachment recovery.
            recoverAttachmentsIfNeeded(id: id)
            resolveCIDImagesIfNeeded(id: id)
            return nil
        }
        guard !bodyLoadAttempted.contains(id) else { return nil }
        bodyLoadAttempted.insert(id)
        return Task {
            guard let loaded = await store.messageBodyForReadingPane(id: id),
                  splitMode || store.openedThreadId == thread.id,
                  let currentIdx = messages.firstIndex(where: { $0.id == id })
            else { return }
            messages[currentIdx] = loaded.message
            bodyPrepByMessageId[id] = loaded.prep
            recoverAttachmentsIfNeeded(id: id)
            resolveCIDImagesIfNeeded(id: id)
        }
    }

    /// Full re-fetch when this card has no attachment chips but Gmail may still
    /// have files (stale body-without-attachments cache). Session-once per id.
    private func recoverAttachmentsIfNeeded(id: String) {
        guard !attachmentRecoverAttempted.contains(id) else { return }
        guard let msg = messages.first(where: { $0.id == id }) else { return }
        let localCount = (attachmentsByMessageId[id] ?? []).count
        guard SyncEngine.shouldRecoverAttachments(
            hasAttachmentFlag: msg.hasAttachment,
            localAttachmentCount: localCount,
            accountRepairCompleted: SyncEngine.attachmentRepairCompleted(
                accountId: msg.accountId)
        ) else { return }
        attachmentRecoverAttempted.insert(id)
        let scale = fontScale
        Task {
            guard let result = await store.recoverAttachmentsIfNeeded(
                message: msg, localAttachmentCount: localCount)
            else { return }
            // Quote scan + document assembly off the main actor. Built from
            // the re-fetched DB body; only used when no CID-inlined body is
            // active (checked again below, after the hop).
            let refetched = result.message
            let prep = await Task.detached(priority: .userInitiated) {
                MessageHTMLPrepBuilder.prep(
                    bodyText: refetched.bodyText,
                    bodyHTML: refetched.bodyHTML,
                    fontScale: scale)
            }.value
            await MainActor.run {
                guard splitMode || store.openedThreadId == thread.id else { return }
                if let idx = messages.firstIndex(where: { $0.id == id }) {
                    var merged = result.message
                    // Keep any session CID-inlined HTML if we already resolved it.
                    if let inlined = cidInlinedHTMLById[id] {
                        merged.bodyHTML = inlined
                    }
                    messages[idx] = merged
                    if cidInlinedHTMLById[id] == nil {
                        bodyPrepByMessageId[id] = prep
                    }
                }
                attachmentsByMessageId[id] = result.attachments
                threadAttachments = messages.flatMap { m in
                    (attachmentsByMessageId[m.id] ?? []).map {
                        (message: m, attachment: $0)
                    }
                }
            }
        }
    }

    /// Download / re-parse Content-ID image parts and rewrite `cid:` → `data:`
    /// for the open card. Local bytes only — not gated on Load images.
    private func resolveCIDImagesIfNeeded(id: String) {
        guard !cidResolveAttempted.contains(id) else { return }
        guard let msg = messages.first(where: { $0.id == id }),
              let html = msg.bodyHTML,
              CIDImageInliner.containsCIDReferences(html)
        else { return }
        cidResolveAttempted.insert(id)
        let atts = attachmentsByMessageId[id] ?? []
        // Pre-inline size gates the oversized-HTML placeholder (see
        // `MessageHTMLPrepBuilder.cidInlinedPrep`).
        let preInlineBytes = html.utf8.count
        let scale = fontScale
        Task {
            guard let result = await store.inlineCIDImages(
                message: msg, attachments: atts, html: html)
            else { return }
            // The inlined body embeds base64 image bytes (often MBs). Scan
            // its quote trail and assemble its documents off the main actor,
            // once, so `MessageCard.init` / body only do lookups.
            let inlinedHTML = result.html
            let cidPrep = await Task.detached(priority: .userInitiated) {
                MessageHTMLPrepBuilder.cidInlinedPrep(
                    inlinedHTML: inlinedHTML,
                    preInlineBytes: preInlineBytes,
                    fontScale: scale)
            }.value
            await MainActor.run {
                guard splitMode || store.openedThreadId == thread.id else { return }
                // Same turn: a card must never see the inlined HTML without
                // its prep (it would fall back to the DB prep's `cid:` head).
                cidInlinedHTMLById[id] = result.html
                cidPrepByMessageId[id] = cidPrep
                attachmentsByMessageId[id] = result.attachments
                // `bodyPrepByMessageId[id]` keeps the DB-HTML prep: cards
                // prefer `cidPrepByMessageId` while an inlined body exists.
                if let refreshed = result.refreshedMessage,
                   let idx = messages.firstIndex(where: { $0.id == id }) {
                    // Keep session-inlined HTML on the card via cidInlinedHTMLById;
                    // update headers/snippet from the re-fetch.
                    var merged = refreshed
                    merged.bodyHTML = result.html
                    messages[idx] = merged
                } else if let idx = messages.firstIndex(where: { $0.id == id }) {
                    var copy = messages[idx]
                    copy.bodyHTML = result.html
                    messages[idx] = copy
                }
                threadAttachments = messages.flatMap { m in
                    (attachmentsByMessageId[m.id] ?? []).map {
                        (message: m, attachment: $0)
                    }
                }
            }
        }
    }

    /// Mount a freshly loaded (or mirrored) payload. Shared by the synchronous
    /// warm path and the awaited fallback so both land identical state.
    private func applyDetailPayload(_ payload: ThreadDetailPayload,
                                    proxy: ScrollViewProxy) {
        let loaded = payload.messages
        // Newest sent + draft cards arrive hydrated; seed so we don't
        // re-query. Shared with refreshMessages' empty→full path.
        bodyLoadAttempted.formUnion(ThreadRefresh.initialBodyLoadSeedIds(in: loaded))
        // Seeded by `init`: that body can be on screen already.
        let isFirstPaint = messages.isEmpty
        messages = loaded
        if isFirstPaint {
            placingMessageId = Self.messageToPlace(in: payload, roles: messageRoles)
        }
        attachmentsByMessageId = payload.attachmentsByMessageId
        bodyPrepByMessageId = payload.bodyPrepByMessageId
        threadAttachments = ThreadRefresh.threadAttachments(in: payload)
        // Anchor on newest sent when multi-message; draft-only falls back to
        // the last row so a pure-draft pane still positions.
        applyScrollAnchor(
            ThreadRefresh.initialScrolledMessageId(in: messages),
            proxy: proxy)
        if inlineComposeActive {
            beginInlineComposeScroll(proxy: proxy)
        }
        // Hydrate the open cards and recover their inline images and attachments.
        seedExpandedMessagesIfNeeded()
        for id in expandedMessageIds {
            recoverAttachmentsIfNeeded(id: id)
            resolveCIDImagesIfNeeded(id: id)
        }
        backfillUnsubscribeHeaders()
    }

    /// Pre-v37 rows have nil List-Unsubscribe. Fill the newest few so the
    /// Gmail-style control appears without a full resync.
    private func backfillUnsubscribeHeaders() {
        let stale = messages
            .filter { $0.listUnsubscribe == nil }
            .sorted { $0.date > $1.date }
            .prefix(3)
        for msg in stale {
            Task { await refreshUnsubscribeHeaders(msg) }
        }
    }

    private func refreshUnsubscribeHeaders(_ message: Message) async {
        guard message.listUnsubscribe == nil else { return }
        guard !unsubscribeRefreshAttempted.contains(message.id) else { return }
        unsubscribeRefreshAttempted.insert(message.id)
        guard let headers = await store.refreshUnsubscribeHeaders(message) else { return }
        guard let idx = messages.firstIndex(where: { $0.id == message.id }) else { return }
        messages[idx].listUnsubscribe = headers.0
        messages[idx].listUnsubscribePost = headers.1
        // Pre-v43 rows: Reply reads this (ReplyRecipients).
        messages[idx].replyToHeader = headers.replyTo
        // Pre-v47 rows: the "delivered to" row reads this (DeliveredAddress).
        messages[idx].deliveredTo = headers.deliveredTo
    }

    /// After the open body's first stable paint, warm prev/next newest-message
    /// HTML into pooled WebViews (using payloads already in the detail LRU
    /// when neighbor prefetch has finished).
    private func armNeighborPrerenderIfNeeded() {
        guard !neighborPrerenderArmed else { return }
        guard splitMode || store.openedThreadId == thread.id else { return }
        neighborPrerenderArmed = true
        let order = store.displayOrder.isEmpty
            ? store.threads.map(\.id)
            : store.displayOrder
        let scale = fontScale
        // Never load remote images for neighbor pre-render — focus-past is not
        // an open, and VIP/always policy must not fire tracking pixels here.
        HTMLBodyNeighborPrerender.schedule(
            openedThreadId: thread.id,
            displayOrder: order,
            fontScale: scale,
            loadPayload: { [store] threadId in
                await store.threadDetailPayload(threadId: threadId).payload
            })
    }

    /// Notion Mail-style meta row under the subject: an attachments menu
    /// (every file in the thread, one click to Quick Look), removable
    /// category chips (Gmail categories, Important, and user labels), and
    /// "Add category" opening the label picker.
    private var threadMetaRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                if !threadAttachments.isEmpty {
                    Menu {
                        ForEach(threadAttachments, id: \.attachment.displayIdentity) { pair in
                            Button {
                                store.quickLookAttachment(pair.attachment, message: pair.message)
                            } label: {
                                Label(pair.attachment.filename, systemImage: "doc")
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "paperclip")
                                .font(.system(size: 11 * fontScale))
                            Text(threadAttachments.count == 1
                                 ? "1 attachment"
                                 : "\(threadAttachments.count) attachments")
                                .font(.system(size: 12 * fontScale))
                        }
                        .foregroundStyle(.secondary)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Attachments in this thread — click to Quick Look")
                }
                ForEach(categoryChipItems, id: \.id) { chip in
                    HStack(spacing: 5) {
                        if let tint = chip.tint {
                            Circle().fill(tint).frame(width: 7, height: 7)
                        }
                        Text(chip.name)
                            .font(.system(size: 11.5 * fontScale, weight: .medium))
                        Button {
                            store.toggleLabel(thread, labelId: chip.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .pmHitTarget(extra: 8)
                        }
                        .buttonStyle(PressScaleButtonStyle()).foregroundStyle(.secondary)
                        .help("Remove \(chip.name)")
                    }
                    .foregroundStyle(chip.tint == nil ? Color.secondary : .primary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background((chip.tint?.opacity(0.15) ?? Color.secondary.opacity(0.1)),
                                in: RoundedRectangle(cornerRadius: 5))
                }
                Button {
                    store.openLabelPicker()
                } label: {
                    Text("Add category")
                        .font(.system(size: 12 * fontScale))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Label this thread (\(store.keyBindings.key(for: .label)))")
                summarySection
                Spacer(minLength: 0)
            }
            .frame(minHeight: 22 * fontScale)
            .padding(.horizontal)
        }
    }

    /// Everything categorizing this thread, Notion Mail-style: Gmail's own
    /// classification (Important, Updates, …) plus the user's labels, all
    /// removable in place.
    private var categoryChipItems: [(id: String, name: String, tint: Color?)] {
        var items: [(id: String, name: String, tint: Color?)] = []
        for label in thread.labels {
            if label == "IMPORTANT" {
                items.append((label, "Important", nil))
            } else if label.hasPrefix("CATEGORY_"), label != "CATEGORY_PERSONAL" {
                items.append((label, String(label.dropFirst("CATEGORY_".count)).capitalized, nil))
            }
        }
        for labelId in userLabelIds {
            let name = store.labelName(labelId, account: thread.accountId) ?? labelId
            items.append((labelId, name, store.labelTint(name, account: thread.accountId)))
        }
        return items
    }

    /// A compact brief at the point of reading. Cached text stays visible when
    /// new mail arrives, with a freshness cue and a refresh action.
    @ViewBuilder
    private var summarySection: some View {
        Group {
            if summaryEligible || persistedSummary != nil || aiSummary != nil || summaryError != nil {
                Button {
                    showingSummary = true
                    if aiSummary == nil, persistedSummary == nil, summaryError == nil, !summarizing {
                        summarizeThread()
                    }
                } label: {
                    Label {
                        Text(summarizing ? "Summarizing…" :
                            (aiSummary != nil || persistedSummary != nil || summaryError != nil
                             ? "View summary" : "Summarize with AI"))
                            .lineLimit(1)
                    } icon: {
                        Image(systemName: "sparkles")
                    }
                }
                .font(.system(size: 12 * fontScale))
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("thread.summarize")
                .popover(isPresented: $showingSummary) {
                    VStack(alignment: .leading, spacing: 8) {
                        ScrollView {
                            Text(aiSummary ?? persistedSummary?.summary
                                 ?? (summarizing ? "Summarizing…" : "Thread summary"))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityIdentifier("thread.summary")
                        if let error = summaryError { Text(error).font(.caption) }
                        HStack {
                            if let row = persistedSummary {
                                Text(summaryFreshnessLabel(row)).font(.caption)
                            }
                            Spacer()
                            if summarizing {
                                Button("Stop") { cancelSummary() }
                            } else {
                                Button("Refresh") { summarizeThread() }
                                    .accessibilityIdentifier("thread.summaryRefresh")
                            }
                        }
                    }
                    .padding()
                    .frame(width: 380, height: 220)
                }
            }
        }

    }

    private func summaryFreshnessLabel(_ row: ThreadSummaryRow) -> String {
        if ThreadSummaryPolicy.isCurrent(row, fingerprint: summaryFingerprint) {
            return "\(row.model) · \(row.updatedAt.formatted(date: .abbreviated, time: .omitted))"
        }
        return row.contentFingerprint == nil
            ? "Refresh to verify this summary" : "New messages since this summary"
    }

    private func cancelSummary() {
        if summarizing { aiSummary = nil }
        summaryRequestId = nil
        summaryTask?.cancel()
        summaryTask = nil
    }

    private func loadPersistedSummary() async {
        let id = thread.id
        let fingerprint = summaryFingerprint
        let row = try? await AppDatabase.shared.dbPool.read { db in
            try ThreadSummaryRow.fetchOne(db, key: id)
        }
        await MainActor.run {
            guard !Task.isCancelled, thread.id == id, summaryFingerprint == fingerprint else { return }
            persistedSummary = row
        }
    }

    private func summarizeThread(quiet: Bool = false) {
        guard !summarizing, !summaryFingerprint.isEmpty else { return }
        summaryError = nil
        aiSummary = nil
        let fingerprint = summaryFingerprint
        summarySourceFingerprint = fingerprint
        // Summary needs full bodies; hydrate anything still header-only.
        let sent = ThreadSummaryPolicy.sentMessages(messages)
        let ids = sent.map(\.id)
        let fullById = Dictionary(uniqueKeysWithValues:
            store.messagesWithBodies(ids: ids).map { ($0.id, $0) })
        let fullMessages = sent.map { fullById[$0.id] ?? $0 }
        let hasMissingBodies = fullMessages.contains {
            ThreadRefresh.needsBodyLoad($0) && !$0.snippet.isEmpty
        }
        let resolved = LLMTaskRunner.resolve(.summaries)
        let budget = resolved?.config.kind == .ollama
            ? LLMPrompts.localThreadContextBudget
            : LLMPrompts.hostedThreadContextBudget
        let body = LLMPrompts.threadContext(
            subject: thread.subject, messages: fullMessages, characterBudget: budget)
        let prompt = LLMPrompts.summarize(subject: thread.subject, body: body,
                                        userEmail: thread.accountId)
        let requestId = UUID()
        summaryRequestId = requestId
        summaryTask = Task { @MainActor in
            defer {
                if summaryRequestId == requestId {
                    summaryRequestId = nil
                    summaryTask = nil
                }
            }
            var accumulated = ""
            do {
                for try await piece in LLMTaskRunner.stream(
                    task: .summaries, prompt: prompt, using: resolved,
                    onNotice: { notice in
                        if summaryRequestId == requestId { summaryError = notice }
                    }) {
                    guard !Task.isCancelled, summaryRequestId == requestId,
                          summaryFingerprint == fingerprint else { return }
                    accumulated += piece
                    aiSummary = accumulated
                }
                guard !Task.isCancelled, summaryRequestId == requestId,
                      summaryFingerprint == fingerprint else { return }
                let text = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty, summaryError == nil {
                    summaryError = "No summary was produced."
                    aiSummary = nil
                } else if hasMissingBodies, summaryError == nil {
                    summaryError = "Some message bodies are unavailable. This summary uses previews; refresh after mail loads."
                } else if summaryError == nil {
                    let row = ThreadSummaryRow(threadId: thread.id, summary: text,
                                               model: resolved?.model ?? "AI", updatedAt: Date(),
                                               contentFingerprint: fingerprint)
                    // Check the source again in the same transaction as the
                    // cache write: sync may land before this view refreshes.
                    do {
                        let saved = try await AppDatabase.shared.dbPool.write { db -> Bool in
                            guard let current = try MailThread.fetchOne(db, key: row.threadId) else { return false }
                            let headers = try Message.filter(Column("threadId") == row.threadId).fetchAll(db)
                            guard ThreadSummaryPolicy.fingerprint(subject: current.subject, messages: headers)
                                    == fingerprint else { return false }
                            try row.save(db)
                            return true
                        }
                        guard !Task.isCancelled, summaryRequestId == requestId else { return }
                        if saved {
                            persistedSummary = row
                            aiSummary = nil
                        } else {
                            aiSummary = nil
                            summaryError = "The conversation changed. Refresh the summary."
                        }
                    } catch {
                        guard !Task.isCancelled, summaryRequestId == requestId else { return }
                        summaryError = "Summary is shown, but couldn't be saved for next time."
                    }
                }
            } catch {
                guard !Task.isCancelled, summaryRequestId == requestId else { return }
                aiSummary = nil
                if !quiet { summaryError = LLMTaskRunner.errorMessage(error, task: .summaries) }
            }
            if quiet, summaryError != nil {
                aiSummary = nil
                summaryError = nil
            }
        }
    }

    /// User-created labels on this thread (system labels stay hidden).
    private var userLabelIds: [String] {
        let known = Set(store.userLabels(forAccount: thread.accountId).map(\.gmailLabelId))
        return thread.labels.filter { known.contains($0) }.sorted {
            (store.labelName($0, account: thread.accountId) ?? $0)
                < (store.labelName($1, account: thread.accountId) ?? $1)
        }
    }

    // MARK: - Share (Markdown)

    /// Hydrate every body so export is complete even for collapsed cards.
    private func messagesForExport() -> [Message] {
        let ids = messages.map(\.id)
        let fullById = Dictionary(uniqueKeysWithValues:
            store.messagesWithBodies(ids: ids).map { ($0.id, $0) })
        return messages.map { fullById[$0.id] ?? $0 }
    }

    private func exportMarkdown() -> String {
        let full = messagesForExport()
        let refs = threadAttachments.map {
            ThreadExporter.AttachmentRef(
                messageId: $0.message.id, filename: $0.attachment.filename)
        }
        return ThreadExporter.markdown(
            subject: thread.subject, messages: full, attachments: refs)
    }

    private func copyThreadAsMarkdown() {
        let md = exportMarkdown()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
    }

    private func saveThreadAsMarkdown() {
        let md = exportMarkdown()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText, .utf8PlainText]
        // UTType for markdown if available — fall back stays .md via nameField.
        if let mdType = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [mdType, .plainText]
        }
        panel.nameFieldStringValue = ThreadExporter.suggestedFilename(
            subject: thread.subject, date: thread.lastDate)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try md.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                // Keep the export: clipboard fallback + tell the user what happened.
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(md, forType: .string)
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "Couldn't save the file"
                    alert.informativeText =
                        "\(error.localizedDescription)\n\nThe Markdown was copied to the clipboard instead."
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }
    }
}

/// Saved Gmail draft rendered in the thread — not a regular MessageCard.
///
/// Gmail/Notion cues: orange "Draft" pill, warm tint, left accent, compact
/// authored preview (no HTML quote trail / "…" gap), and Continue/Discard
/// actions on the card itself so edit isn't only at the top of the pane.
struct DraftMessageCard: View {
    @Environment(MailStore.self) var store
    @AppStorage("fontScale") private var fontScale = 1.0
    let message: Message
    let onNeedBody: () -> Void

    private var preview: String {
        QuotedReply.authoredPreview(text: message.bodyText, html: message.bodyHTML)
    }

    private var toSummary: String {
        let names = MessageParser.splitAddresses(message.toHeader)
            .map { store.participantDisplayName(fromHeader: $0) }
            .filter { !$0.isEmpty }
        if names.isEmpty { return "No recipients" }
        if names.count == 1 { return "To \(names[0])" }
        return "To \(names[0]) +\(names.count - 1)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Tap-to-edit on chrome + preview only. Buttons sit outside the
            // gesture so Discard isn't stolen by editDraft on macOS (a parent
            // onTapGesture over Buttons often wins the hit test).
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 8) {
                    Text("Draft")
                        .font(.system(size: 11 * fontScale, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange, in: Capsule())
                    Text("Not sent")
                        .font(.system(size: 12 * fontScale, weight: .medium))
                        .foregroundStyle(Color.orange)
                    Spacer(minLength: 8)
                    Text(message.date, format: message.date.messageHeaderFormat)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    // Sender/recipient chrome is muted like the preview: a draft
                    // is not a message in the conversation, so it must not read
                    // with a sent card's primary-text weight.
                    Text(store.participantDisplayName(fromHeader: message.fromHeader))
                        .font(.system(size: 13.5 * fontScale, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(toSummary)
                        .font(.system(size: 12.5 * fontScale))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                if ThreadDetailView.needsBodyLoad(message) {
                    Text("Loading draft…")
                        .font(.system(size: 13.5 * fontScale))
                        .foregroundStyle(.secondary)
                } else if preview.isEmpty {
                    Text("Empty draft — click Continue to write")
                        .font(.system(size: 13.5 * fontScale))
                        .foregroundStyle(.secondary)
                        .italic()
                } else {
                    // No textSelection: preview is tap-to-edit, so a selection
                    // gesture would fight the hit target.
                    Text(preview)
                        .font(.system(size: 14 * fontScale))
                        .foregroundStyle(.secondary)
                        .lineSpacing(4)
                        .lineLimit(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { store.editDraft(message) }

            HStack(spacing: 8) {
                Button {
                    store.editDraft(message)
                } label: {
                    Label("Continue", systemImage: "pencil")
                        .font(.system(size: 12.5 * fontScale))
                }
                .buttonStyle(.borderedProminent)
                .help("Continue editing this draft")
                Button(role: .destructive) {
                    store.confirmingDraftDelete = message
                } label: {
                    Text("Discard")
                        .font(.system(size: 12.5 * fontScale))
                }
                .buttonStyle(.bordered)
                .help("Delete this draft")
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        }
        .padding(16)
        .padding(.leading, 4) // room for the accent bar inside the card
        .background(
            RoundedRectangle(cornerRadius: PMRadius.md)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(alignment: .leading) {
            // Gmail-ish draft accent: solid orange rail, not a full red banner.
            UnevenRoundedRectangle(
                topLeadingRadius: PMRadius.md,
                bottomLeadingRadius: PMRadius.md,
                bottomTrailingRadius: 0,
                topTrailingRadius: 0
            )
            .fill(Color.orange)
            .frame(width: 4)
        }
        .overlay {
            RoundedRectangle(cornerRadius: PMRadius.md)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        }
        .pmCardElevation(cornerRadius: PMRadius.md)
        .pmPointingHandCursor()
        .onAppear { onNeedBody() }
        .help("Continue editing this draft")
    }
}

struct MessageCard: View {
    @Environment(MailStore.self) var store
    @AppStorage("fontScale") private var fontScale = 1.0
    /// Settings → Appearance. Default `.ask` so tracking pixels stay blocked.
    @AppStorage(RemoteImagePolicy.defaultsKey) private var remoteImagePolicyRaw =
        RemoteImagePolicy.ask.rawValue
    let message: Message
    let isLast: Bool
    let attachments: [AttachmentRow]
    /// Off-main precomputed trail + assembled documents from the repository.
    let bodyPrep: MessageHTMLPrep?
    /// Session-only body with `cid:` images rewritten to `data:` URIs.
    /// When set, preferred over `message.bodyHTML` / repository docs.
    let cidInlinedHTML: String?
    /// Off-main prep for `cidInlinedHTML` (trail, pre-inline byte gate,
    /// documents). Set together with `cidInlinedHTML` by the parent.
    let cidPrep: MessageHTMLPrep?
    /// Single-active reading pane vs multi-open side-by-side compose.
    let expandPolicy: MessageExpandPolicy
    @Binding var expandedMessageIds: Set<String>
    /// Session-wide opt-in shared by every card in the open thread.
    @Binding var loadImagesForThread: Bool
    /// Runs just before this card opens or closes.
    let onWillToggle: () -> Void
    /// Parent paints the body out of sight, then runs the closure.
    let onPrepareOpen: (@escaping () -> Void) -> Void
    let onReply: () -> Void
    /// Parent owns the confirmation dialog for sender blocking.
    let onBlockSender: (String) -> Void
    /// Parent loads the body when a collapsed header-only card expands.
    let onNeedBody: () -> Void
    /// Parent arms neighbor HTML pre-render after this card's body settles.
    let onBodyRevealed: () -> Void
    let onBodySettled: () -> Void
    /// Parent shows the Gmail-style unsubscribe confirm for this message.
    let onUnsubscribe: () -> Void
    /// Parent fills List-Unsubscribe on pre-v37 rows (nil).
    let onNeedUnsubscribeHeaders: () -> Void
    // Full FROM/TO/CC rows (Notion Mail's "Show more"); compact by default.
    @State private var recipientsExpanded = false
    @State private var htmlHeight: CGFloat = 120
    /// Per-message opt-in when policy is ask/vip and the sender isn't allowed.
    @State private var loadRemoteImages = false
    /// Manual escape hatch: render multipart plain text instead of HTML.
    /// Useful for privacy-sensitive transactional mail when remote images are
    /// blocked and the HTML shell is unreadable — not an automatic switch.
    @State private var showPlainText = false
    /// Giant HTML bodies require an explicit click before WebKit receives the
    /// full document. This stays scoped to the card/session.
    @State private var approvedOversizedHTML = false
    // The quoted reply trail below the new text stays collapsed behind a "…"
    // pill (Gmail-style) on every message — threads repeat their history in
    // each body, so showing it all drowns the actual message.
    @State private var showQuoted = false
    /// The authored text above a plain-text quoted trail; nil when there is
    /// nothing to collapse (always nil for HTML bodies).
    private let textHead: String?
    /// Raw authored HTML above a structured quote container. Loading this
    /// instead of hiding the full trail with CSS avoids parsing repeated mail.
    private let htmlHead: String?
    private let htmlBytes: Int
    private let htmlHeadBytes: Int
    /// Whether this message carries a collapsible quoted trail — HTML bodies
    /// load only `htmlHead`, plain text renders `textHead`.
    private let hasQuotedTrail: Bool
    /// Pre-assembled WebKit documents (nil when scale mismatched or absent).
    private let htmlDocuments: MessageHTMLDocuments?

    /// Fallback NSCache for cards opened without a repository prep (e.g. rare
    /// main-thread-only paths). Primary path is `bodyPrep` from the actor.
    private final class TrailCacheEntry {
        let textHead: String?
        let htmlHead: String?
        let hasTrail: Bool
        let htmlBytes: Int
        let htmlHeadBytes: Int

        init(textHead: String?, htmlHead: String?, hasTrail: Bool,
             htmlBytes: Int, htmlHeadBytes: Int) {
            self.textHead = textHead
            self.htmlHead = htmlHead
            self.hasTrail = hasTrail
            self.htmlBytes = htmlBytes
            self.htmlHeadBytes = htmlHeadBytes
        }

        var cacheCost: Int {
            htmlHeadBytes + (textHead?.utf8.count ?? 0)
        }
    }

    private static let maximumTrailCacheCost = 2 * 1_024 * 1_024
    private static let maximumTrailCacheEntries = 128
    private static let trailCache: NSCache<NSString, TrailCacheEntry> = {
        let cache = NSCache<NSString, TrailCacheEntry>()
        cache.countLimit = maximumTrailCacheEntries
        cache.totalCostLimit = maximumTrailCacheCost
        return cache
    }()

    private static func cacheTrail(_ entry: TrailCacheEntry, for id: String) {
        guard entry.cacheCost <= maximumTrailCacheCost else { return }
        trailCache.setObject(entry, forKey: id as NSString, cost: entry.cacheCost)
    }

    init(message: Message, isLast: Bool,
         attachments: [AttachmentRow] = [],
         bodyPrep: MessageHTMLPrep? = nil,
         cidInlinedHTML: String? = nil,
         cidPrep: MessageHTMLPrep? = nil,
         expandPolicy: MessageExpandPolicy = .single,
         expandedMessageIds: Binding<Set<String>>,
         loadImagesForThread: Binding<Bool> = .constant(false),
         onWillToggle: @escaping () -> Void = {},
         onPrepareOpen: @escaping (@escaping () -> Void) -> Void = { $0() },
         onReply: @escaping () -> Void,
         onBlockSender: @escaping (String) -> Void = { _ in },
         onNeedBody: @escaping () -> Void = {},
         onBodyRevealed: @escaping () -> Void = {},
         onBodySettled: @escaping () -> Void = {},
         onUnsubscribe: @escaping () -> Void = {},
         onNeedUnsubscribeHeaders: @escaping () -> Void = {}) {
        self.message = message
        self.isLast = isLast
        self.attachments = attachments
        self.bodyPrep = bodyPrep
        self.cidInlinedHTML = cidInlinedHTML
        self.cidPrep = cidPrep
        self.expandPolicy = expandPolicy
        self._expandedMessageIds = expandedMessageIds
        self._loadImagesForThread = loadImagesForThread
        self.onWillToggle = onWillToggle
        self.onPrepareOpen = onPrepareOpen
        self.onReply = onReply
        self.onBlockSender = onBlockSender
        self.onNeedBody = onNeedBody
        self.onBodyRevealed = onBodyRevealed
        self.onBodySettled = onBodySettled
        self.onUnsubscribe = onUnsubscribe
        self.onNeedUnsubscribeHeaders = onNeedUnsubscribeHeaders
        let hasBody = !ThreadDetailView.needsBodyLoad(message)
        // CID-inlined HTML already embeds image bytes; prefer its prep over
        // the repository prep (which still has unresolved `cid:`). The parent
        // built it off-main — init runs on every parent body pass, so the
        // multi-MB quote scan that used to live here must not.
        if hasBody, let inlined = cidInlinedHTML, !inlined.isEmpty {
            let prep = cidPrep ?? .empty
            textHead = nil
            htmlHead = prep.htmlHead
            hasQuotedTrail = prep.hasQuotedTrail
            // Pre-inline size (see `MessageHTMLPrepBuilder.cidInlinedPrep`).
            htmlBytes = prep.htmlBytes
            htmlHeadBytes = prep.htmlHeadBytes
            htmlDocuments = prep.documents
        } else if hasBody, let prep = bodyPrep {
            textHead = prep.textHead
            htmlHead = prep.htmlHead
            hasQuotedTrail = prep.hasQuotedTrail
            htmlBytes = prep.htmlBytes
            htmlHeadBytes = prep.htmlHeadBytes
            htmlDocuments = prep.documents
        } else if hasBody, let cached = Self.trailCache.object(forKey: message.id as NSString) {
            textHead = cached.textHead
            htmlHead = cached.htmlHead
            hasQuotedTrail = cached.hasTrail
            htmlBytes = cached.htmlBytes
            htmlHeadBytes = cached.htmlHeadBytes
            htmlDocuments = nil
        } else if hasBody {
            let fullHTMLBytes = message.bodyHTML?.utf8.count ?? 0
            // Prefer structured HTML collapse (gmail_quote / cite). When HTML
            // has no marker but plain text still has a `>` / "On … wrote:"
            // trail, keep a text head so "…" can hide it (some clients ship
            // nested history as plain `>` lines inside a single HTML div).
            // Giant bodies skip all whole-body trail scans and go straight to
            // the explicit-load placeholder; scanning them on the main actor
            // would defeat the guard before WebKit even mounts.
            let detectedHTMLHead: String? = {
                guard let html = message.bodyHTML, !html.isEmpty else { return nil }
                if fullHTMLBytes <= HTMLBodyRenderPolicy.maximumAutomaticBytes {
                    return QuotedReply.authoredHTMLHead(html)
                }
                return QuotedReply.authoredHTMLHead(
                    html,
                    scanCharacterLimit: HTMLBodyRenderPolicy.oversizedQuoteScanCharacterLimit)
            }()
            if let head = detectedHTMLHead {
                textHead = nil
                htmlHead = head
                hasQuotedTrail = true
            } else if fullHTMLBytes <= HTMLBodyRenderPolicy.maximumAutomaticBytes,
                      let head = QuotedReply.splitText(message.bodyText)?.head {
                textHead = head
                htmlHead = nil
                hasQuotedTrail = true
            } else {
                textHead = nil
                htmlHead = nil
                hasQuotedTrail = false
            }
            htmlBytes = fullHTMLBytes
            htmlHeadBytes = htmlHead?.utf8.count ?? 0
            htmlDocuments = nil
            Self.cacheTrail(TrailCacheEntry(
                textHead: textHead,
                htmlHead: htmlHead,
                hasTrail: hasQuotedTrail,
                htmlBytes: htmlBytes,
                htmlHeadBytes: htmlHeadBytes), for: message.id)
        } else {
            textHead = nil
            htmlHead = nil
            hasQuotedTrail = false
            htmlBytes = 0
            htmlHeadBytes = 0
            htmlDocuments = nil
        }
    }

    private func toggleExpanded() {
        guard expanded else { return expandCard() }
        // Not animated: interpolating heights slides the headers around.
        onWillToggle()
        expandedMessageIds = expandPolicy.applyingToggle(
            id: message.id, currently: expandedMessageIds)
    }

    private func expandCard() {
        guard !expanded else { return }
        // The card opens, and another one closes, when the body is ready.
        onPrepareOpen {
            onWillToggle()
            expandedMessageIds = expandPolicy.applyingExpand(
                id: message.id, currently: expandedMessageIds)
            onNeedBody()
        }
    }

    private var expanded: Bool {
        expandedMessageIds.contains(message.id)
    }

    private var remoteImagePolicy: RemoteImagePolicy {
        RemoteImagePolicy(rawValue: remoteImagePolicyRaw) ?? .ask
    }

    /// Policy + VIP list + per-message / per-thread opt-in. VIP auto-load is
    /// gated on Gmail's auth verdict so a spoofed From: can't fire trackers.
    private var allowRemoteImages: Bool {
        RemoteImagePolicy.allows(
            message, policy: remoteImagePolicy, vipEmails: store.vipEmails,
            messageOptIn: loadRemoteImages, threadOptIn: loadImagesForThread)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                // Notion Mail-style header: sender name + address, with a
                // compact "To me ⌄" summary that expands into full FROM/TO/CC
                // rows. Every participant is clickable (draft/search/copy).
                // Claim remaining width so long From names/emails can use the
                // space left of the action cluster instead of middle-truncating
                // into "Ale…sque abda…y.edu" while Spacer steals the free room.
                VStack(alignment: .leading, spacing: 3) {
                    if expanded {
                        if recipientsExpanded {
                            recipientGrid
                        } else {
                            compactRecipientGrid
                        }
                    } else {
                        Text(store.participantDisplayName(fromHeader: message.fromHeader))
                            .font(.system(size: 14 * fontScale, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                    }
                }
                // Sole infinite-flex child of the header HStack so leftover
                // width goes entirely to the From/To column. A trailing
                // Spacer would split free space 50/50 and reintroduce the
                // "truncated name + blank gap" symptom at half magnitude.
                .frame(maxWidth: .infinity, alignment: .leading)
                if expanded, message.bodyHTML != nil, !message.bodyText.isEmpty {
                    Button {
                        showPlainText.toggle()
                    } label: {
                        Text(showPlainText ? "Show HTML" : "Show plain text")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help(showPlainText
                          ? "Render the HTML body again"
                          : "Show the multipart plain-text alternative (no remote images; useful when HTML is unreadable)")
                }
                if expanded, message.bodyHTML != nil, !allowRemoteImages, !showPlainText {
                    // Click loads this message; chevron / long-press offers the thread.
                    Menu {
                        Button("This conversation") { loadImagesForThread = true }
                    } label: {
                        Text("Load images")
                            .font(.caption)
                    } primaryAction: {
                        loadRemoteImages = true
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Remote images can track opens. Click for this message; menu for the whole conversation. VIP auto-load and Always are in Settings → Appearance.")
                }
                if expanded {
                    Button {
                        store.openCompose(.init(replyTo: message))
                    } label: {
                        Image(systemName: "arrowshape.turn.up.left")
                            .font(.system(size: 12 * fontScale))
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Reply (\(store.keyBindings.key(for: .reply)))")
                    .accessibilityLabel("Reply")
                    if ReplyComposer.hasAdditionalReplyAllRecipients(
                        message, ownAddresses: store.ownEmailAddresses) {
                        Button {
                            store.openCompose(.init(replyTo: message, replyAll: true))
                        } label: {
                            Image(systemName: "arrowshape.turn.up.left.2")
                                .font(.system(size: 12 * fontScale))
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Reply all (\(store.keyBindings.key(for: .replyAll)))")
                        .accessibilityLabel("Reply all")
                    }
                    Button {
                        store.openCompose(.init(replyTo: message, forward: true))
                    } label: {
                        Image(systemName: "arrowshape.turn.up.right")
                            .font(.system(size: 12 * fontScale))
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Forward this message (\(store.keyBindings.key(for: .forward))) · starts a new conversation")
                    .accessibilityLabel("Forward this message")
                }
                Text(message.date, format: message.date.messageHeaderFormat)
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button {
                    toggleExpanded()
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(expanded ? "Collapse" : "Expand")
                .accessibilityLabel(expanded ? "Collapse" : "Expand")
            }
            .contentShape(Rectangle())
            .onTapGesture {
                toggleExpanded()
            }
            .pmPointingHandCursor()

            if expanded {
                // Collapsed cards never mount HTMLBodyView (gated on expanded).
                // Header-only rows show nothing until the parent hydrates the body.
                //
                // When we only have a plain-text head (no structured HTML quote),
                // show that head while collapsed — even if bodyHTML exists —
                // so nested `>` history doesn't stay visible by default.
                if hasQuotedTrail, let head = textHead, !showQuoted {
                    PlainTextBody(text: head, fontScale: fontScale)
                } else if showPlainText, !message.bodyText.isEmpty {
                    // Manual plain-text escape hatch (see header control).
                    PlainTextBody(text: message.bodyText, fontScale: fontScale)
                } else if let html = (cidInlinedHTML ?? message.bodyHTML), !html.isEmpty {
                    // Structured quotes are removed before WebKit sees the
                    // document. Besides avoiding repeated history parsing,
                    // this gives head/full loads distinct constant-time ids.
                    let useAuthoredHTML = textHead == nil && !showQuoted
                        && htmlHead != nil
                    let renderedHTML = useAuthoredHTML ? (htmlHead ?? html) : html
                    let renderedBytes = useAuthoredHTML ? htmlHeadBytes : htmlBytes
                    if HTMLBodyRenderPolicy.requiresExplicitLoad(
                        byteCount: renderedBytes,
                        userApproved: approvedOversizedHTML) {
                        oversizedHTMLPlaceholder(byteCount: renderedBytes)
                    } else {
                        // `htmlDocuments` matches the HTML on screen: CID
                        // prep for inlined bodies, repository prep otherwise.
                        // Font-scale mismatch → no docs; HTMLBodyView then
                        // assembles off-main from `html`.
                        let docsForScale: MessageHTMLDocuments? = {
                            guard let docs = htmlDocuments,
                                  abs(docs.fontScale - fontScale) < 0.001
                            else { return nil }
                            return docs
                        }()
                        // Lookup only — an allowed variant that is not built
                        // yet comes back nil and is built off-main by the
                        // view (which also fills the shared memo).
                        let preassembled = docsForScale?.readyDocument(
                            authored: useAuthoredHTML,
                            allowRemoteImages: allowRemoteImages)
                        let bodyContentID = HTMLBodyRequest.contentID(
                            messageId: message.id, authored: useAuthoredHTML,
                            inlined: cidInlinedHTML != nil)
                        HTMLBodyView(
                            contentID: bodyContentID,
                            html: renderedHTML,
                            preassembledDocument: preassembled,
                            documents: docsForScale,
                            documentIsAuthored: useAuthoredHTML,
                            allowRemoteImages: allowRemoteImages,
                            fontScale: fontScale,
                            height: $htmlHeight,
                            onRevealed: onBodyRevealed,
                            onSettled: onBodySettled)

                    }
                } else if !message.bodyText.isEmpty {
                    // Collapsed plain-text heads are handled above; this branch
                    // is full body (no trail, or showQuoted).
                    PlainTextBody(text: message.bodyText, fontScale: fontScale)
                }
                if hasQuotedTrail {
                    // Same pill as the compose card: the trail is one click
                    // away, and one more click tucks it back.
                    Button {
                        // Showing the full trail is itself an explicit request
                        // to load it. Keep the authored head visible instead of
                        // replacing it with another confirmation placeholder.
                        if !showQuoted,
                           HTMLBodyRenderPolicy.quoteExpansionApprovesFullBody(
                               byteCount: htmlBytes) {
                            approvedOversizedHTML = true
                        }
                        showQuoted.toggle()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13 * fontScale, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(showQuoted ? "Hide quoted text" : "Show quoted text")
                    .accessibilityLabel(showQuoted ? "Hide quoted text" : "Show quoted text")
                }
                // Calendar invites get a Gmail/Notion-style Accept card; the
                // .ics itself is hidden from the generic attachment chips so
                // it isn't double-presented as a dumb file. uniqueCalendar…
                // collapses Google's text/calendar + application/ics pair
                // (and already-synced duplicate rows) to one card.
                let calendarAtts = CalendarInvite.uniqueCalendarAttachments(attachments)
                let fileAtts = attachments.filter {
                    !CalendarInvite.isCalendarAttachment(
                        mimeType: $0.mimeType, filename: $0.filename)
                }
                if !calendarAtts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(calendarAtts, id: \.displayIdentity) { att in
                            CalendarInviteCard(message: message, attachment: att,
                                               fontScale: fontScale)
                        }
                    }
                }
                if !fileAtts.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if fileAtts.count > 1 {
                                Button {
                                    store.saveAllAttachments(fileAtts, message: message)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "arrow.down.to.line")
                                        Text("Download all (\(fileAtts.count))")
                                            .font(.system(size: 12, weight: .medium))
                                    }
                                    .padding(.horizontal, 10).padding(.vertical, 8)
                                    .background(Color.notionAccent.opacity(0.15),
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .contentShape(RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                                .help("Save every attachment to a folder you choose")
                            }
                            ForEach(fileAtts, id: \.displayIdentity) { att in
                                MessageAttachmentChip(
                                    filename: att.filename,
                                    sizeBytes: att.size,
                                    iconName: iconName(for: att.mimeType),
                                    onQuickLook: {
                                        store.quickLookAttachment(att, message: message)
                                    },
                                    onSave: {
                                        store.saveAttachment(att, message: message)
                                    },
                                    onOpen: {
                                        store.openAttachment(att, message: message)
                                    }
                                )
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                // Notion Mail-style action bar on every message.
                HStack(spacing: 8) {
                    Button {
                        store.openCompose(.init(replyTo: message))
                    } label: {
                        Label("Reply", systemImage: "arrowshape.turn.up.left")
                            .font(.system(size: 12.5 * fontScale))
                    }
                    .buttonStyle(.bordered)
                    if ReplyComposer.hasAdditionalReplyAllRecipients(
                        message, ownAddresses: store.ownEmailAddresses) {
                        Button {
                            store.openCompose(.init(replyTo: message, replyAll: true))
                        } label: {
                            Label("Reply all", systemImage: "arrowshape.turn.up.left.2")
                                .font(.system(size: 12.5 * fontScale))
                        }
                        .buttonStyle(.bordered)
                        .help("Reply all (\(store.keyBindings.key(for: .replyAll)))")
                    }
                    Button {
                        store.openCompose(.init(replyTo: message, forward: true))
                    } label: {
                        Label("Forward", systemImage: "arrowshape.turn.up.right")
                            .font(.system(size: 12.5 * fontScale))
                    }
                    .buttonStyle(.bordered)
                    .help("Forward this message · starts a new conversation")
                }
                .padding(.top, 4)

                // Which of your Gmail filters match this message — collapsed
                // by default; toggle the header to expand. Hidden until the
                // account's filters have loaded and at least one hits.
                MatchingFiltersSection(message: message, fontScale: fontScale)
            } else {
                Text(message.snippet.decodingHTMLEntities())
                    .font(.system(size: 12.5 * fontScale)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: PMRadius.md).fill(Color(nsColor: .controlBackgroundColor)))
        // Layered elevation reads cleaner than a hard separator ring on varied
        // backgrounds (light/dark, reading-pane chrome).
        .pmCardElevation(cornerRadius: PMRadius.md)
        .contentShape(Rectangle())
        .onTapGesture {
            if !expanded {
                expandCard()
            }
        }
        // Collapsed cards are clickable everywhere, so show the pointing hand
        // over the whole card (the header row handles its own cursor when expanded).
        .pmPointingHandCursor(enabled: !expanded)
        .onAppear {
            // Parent seeds the open set on payload apply. Cards that land
            // already expanded (or the single last-card default before seed)
            // still need body hydration.
            if isLast, expandedMessageIds.isEmpty {
                expandedMessageIds = expandPolicy.applyingExpand(
                    id: message.id, currently: expandedMessageIds)
                onNeedBody()
            } else if expanded {
                onNeedBody()
            }
            if message.listUnsubscribe == nil {
                onNeedUnsubscribeHeaders()
            }
        }
    }

    private func oversizedHTMLPlaceholder(byteCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Large HTML message", systemImage: "doc.richtext")
                .font(.system(size: 13 * fontScale, weight: .semibold))
            Text("This body is \(byteSize(byteCount)). Loading it may briefly slow the reading pane.")
                .font(.system(size: 12.5 * fontScale))
                .foregroundStyle(.secondary)
            // Gmail's snippet is already short. Do not call authoredPreview
            // here: its plain-text/HTML quote detection is intentionally
            // thorough and would scan the giant body this placeholder avoids.
            let preview = message.snippet.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !preview.isEmpty {
                Text(String(preview.prefix(HTMLBodyRenderPolicy.previewCharacterLimit)))
                    .font(.system(size: 13 * fontScale))
                    .lineLimit(8)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Button("Load full HTML") {
                approvedOversizedHTML = true
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Own address this message reached. `needsOwnRow` when To / Cc do not
    /// already show it (Bcc, mailing list, forwarding).
    private var deliveredAddress: DeliveredAddress.Result {
        DeliveredAddress.resolve(message, ownEmails: store.ownEmailAddresses)
    }

    /// Show the "delivered to" row only when it adds information: the
    /// address is not in To / Cc, and the message is not the user's own
    /// sent mail (except an own Bcc). A bare mailbox guess shows only when
    /// more than one account is linked (unified inbox).
    private var showsDeliveredRow: Bool {
        let delivered = deliveredAddress
        guard delivered.needsOwnRow else { return false }
        switch delivered.source {
        case .to, .cc: return false
        case .bcc: return true
        case .delivered, .mailbox:
            let sender = MessageParser.emailAddress(message.fromHeader)
            let sentByMe = store.ownEmailAddresses.contains {
                $0.caseInsensitiveCompare(sender) == .orderedSame
            } || sender.caseInsensitiveCompare(message.accountId) == .orderedSame
            if sentByMe { return false }
            // One address, one account: the row would only ever repeat it.
            let several = store.ownEmailAddresses.count > 1 || store.accounts.count > 1
            if delivered.source == .mailbox { return store.accounts.count > 1 }
            return several
                || delivered.email.caseInsensitiveCompare(message.accountId) != .orderedSame
        }
    }

    private var deliveredHelp: String {
        switch deliveredAddress.source {
        case .bcc: return "You sent this as Bcc to this address"
        case .delivered, .mailbox:
            return "This message came to this address. You were Bcc'd, or it came through a list or a forward."
        case .to, .cc: return ""
        }
    }

    private var deliveredRow: some View {
        GridRow {
            recipientRole(deliveredAddress.source == .bcc ? "BCC" : "VIA")
            Text(deliveredLabel)
                .font(.system(size: 12.5 * fontScale))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(deliveredHelp)
                .accessibilityLabel("Delivered to \(deliveredAddress.email)")
        }
    }

    /// "me · alias@x.com" so the exact address is always visible.
    private var deliveredLabel: String {
        let email = deliveredAddress.email
        let own = store.ownEmailAddresses.contains { $0.caseInsensitiveCompare(email) == .orderedSame }
            || store.accounts.contains { $0.id.caseInsensitiveCompare(email) == .orderedSame }
        return own ? "me · \(email)" : email
    }

    /// Compact recipient value: "me", "Van Ju +3" (extras include Cc).
    private var recipientSummary: String {
        let own = Set(store.ownEmailAddresses.map { $0.lowercased() })
            .union(store.accounts.map { $0.id.lowercased() })
        let recipients = MessageParser.splitAddresses(message.toHeader)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let ccCount = MessageParser.splitAddresses(message.ccHeader)
            .filter { $0.contains("@") }.count
        guard let first = recipients.first else { return "—" }
        let firstName = own.contains(MessageParser.emailAddress(first).lowercased())
            ? "me" : MessageParser.displayName(fromHeader: first)
        let extra = recipients.count - 1 + ccCount
        return extra > 0 ? "\(firstName) +\(extra)" : firstName
    }

    /// The compact and expanded headers share the same fixed role column.
    /// This keeps bare email addresses and the disclosure chevron optically
    /// aligned instead of centering the glyph against a wrapped text block.
    private var compactRecipientGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline,
             horizontalSpacing: 12,
             verticalSpacing: 3) {
            GridRow {
                recipientRole("FROM")
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    participantMenu(
                        message.fromHeader,
                        nameSize: 14,
                        nameWeight: .semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    unsubscribeButton
                }
            }
            GridRow {
                recipientRole("TO")
                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        recipientsExpanded = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(recipientSummary)
                            .font(.system(size: 12.5 * fontScale))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8 * fontScale,
                                          weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 12, height: 12,
                                   alignment: .center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("To \(recipientSummary)")
                .accessibilityHint("Show all senders and recipients")
                .help("Show all senders and recipients")
            }
            if showsDeliveredRow { deliveredRow }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var unsubscribeButton: some View {
        if ListUnsubscribe.offer(from: message) != nil {
            Button("Unsubscribe", action: onUnsubscribe)
                .buttonStyle(.plain)
                .font(.system(size: 12 * fontScale))
                .foregroundStyle(.secondary)
                .fixedSize()
                .help("Unsubscribe from this mailing list")
        }
    }

    private func recipientRole(_ role: String) -> some View {
        Text(role)
            .font(.system(size: 10 * fontScale, weight: .medium))
            .foregroundStyle(.tertiary)
            .gridColumnAlignment(.leading)
    }

    /// Full participant details, Notion Mail-style: FROM / TO / CC rows with
    /// one clickable participant per line, and "Show less" to tuck it back.
    private var recipientGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
            recipientRows("FROM", header: message.fromHeader)
            recipientRows("TO", header: message.toHeader)
            recipientRows("CC", header: message.ccHeader)
            if showsDeliveredRow { deliveredRow }
            GridRow {
                Text("")
                Button("Show less") {
                    withAnimation(.easeOut(duration: 0.12)) { recipientsExpanded = false }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12 * fontScale))
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func recipientRows(_ role: String, header: String) -> some View {
        let addresses = MessageParser.splitAddresses(header)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        ForEach(Array(addresses.enumerated()), id: \.offset) { index, address in
            GridRow {
                Text(index == 0 ? role : "")
                    .font(.system(size: 10 * fontScale, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .gridColumnAlignment(.leading)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    participantMenu(address)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if role == "FROM", index == 0 { unsubscribeButton }
                }
            }
        }
    }

    /// A clickable participant: name + address, opening a Notion Mail-style
    /// menu (draft to them, search their mail, copy, VIP, split, block).
    @ViewBuilder
    private func participantMenu(_ raw: String, nameSize: CGFloat = 12.5,
                                 nameWeight: Font.Weight = .regular) -> some View {
        let email = MessageParser.emailAddress(raw)
        let name = store.participantDisplayName(fromHeader: raw)
        let showEmail = name.lowercased() != email.lowercased()
        // Canonical "is this me" set (accounts ∪ send-as aliases) — same as
        // reply-all / participant labeling elsewhere in this file.
        let ownEmails = store.ownEmailAddresses
        let vipAction = ParticipantMenuVIP.action(
            email: email,
            vipEmails: store.vipEmails,
            ownEmails: ownEmails)
        Menu {
            Button {
                store.openCompose(.init(replyTo: nil, prefillTo: email))
            } label: {
                Label("Draft email to \(name)", systemImage: "square.and.pencil")
            }
            Button {
                store.commitSearch("from:\(email)")
            } label: {
                Label("Search emails from \(name)", systemImage: "magnifyingglass")
            }
            Divider()
            Button("Copy \"\(email)\"") { copyToPasteboard(email) }
            if showEmail {
                Button("Copy \"\(name)\"") { copyToPasteboard(name) }
            }
            // VIP / split / block only make sense for other people's addresses.
            // VIP sits between copy and split so promoting a sender is one
            // click from the same menu that opens when you click their name.
            if let vipAction {
                Divider()
                Button {
                    switch vipAction {
                    case .add(let e): store.addVIP(e)
                    case .remove(let e): store.removeVIP(e)
                    }
                } label: {
                    Label(ParticipantMenuVIP.title(for: vipAction),
                          systemImage: ParticipantMenuVIP.systemImage(for: vipAction))
                }
            }
            if !ownEmails.contains(email.lowercased()) {
                Divider()
                Button {
                    store.splitFromInbox(matching: email, named: name)
                } label: {
                    Label("Split \(name) from Inbox", systemImage: "arrow.triangle.branch")
                }
                if let domain = email.split(separator: "@").last.map(String.init),
                   domain.contains(".") {
                    Button {
                        store.splitFromInbox(matching: "@\(domain)", named: domain)
                    } label: {
                        Label("Split \(domain) from Inbox", systemImage: "at")
                    }
                }
                Divider()
                if store.isBlocked(email) {
                    Button {
                        store.unblockSender(email)
                    } label: {
                        Label("Unblock \(email)", systemImage: "person.crop.circle.badge.checkmark")
                    }
                } else {
                    Button(role: .destructive) {
                        onBlockSender(email)
                    } label: {
                        Label("Block \(email)", systemImage: "person.crop.circle.badge.xmark")
                    }
                }
            }
        } label: {
            // Label hugs its text so whitespace to the right still falls
            // through to the header's collapse onTapGesture. The Menu's
            // outer maxWidth frame (below) expands layout proposal only.
            participantLabel(name: name, email: email, showEmail: showEmail,
                             nameSize: nameSize, nameWeight: nameWeight)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(email)
    }

    /// Progressive disclosure for the participant chip: full name+email when
    /// it fits, else a tail-truncated name (email stays in `.help` / menu).
    /// Avoids dual middle-truncation that produced unreadable fragments
    /// like "Ale…sque abda…y.edu".
    @ViewBuilder
    private func participantLabel(name: String, email: String, showEmail: Bool,
                                  nameSize: CGFloat, nameWeight: Font.Weight) -> some View {
        let nameFont = Font.system(size: nameSize * fontScale, weight: nameWeight)
        let emailFont = Font.system(size: (nameSize - 1.5) * fontScale)
        if showEmail {
            // Two alternatives only: a non-fixedSize name with .tail already
            // "fits" any proposal by truncating, so a middle name-only tier
            // would never be selected.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(nameFont)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(email)
                        .font(emailFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(name)
                    .font(nameFont)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else {
            Text(name)
                .font(nameFont)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func byteSize(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func iconName(for mime: String) -> String {
        if mime.hasPrefix("image/") { return "photo" }
        if mime.contains("pdf") { return "doc.richtext" }
        if mime.contains("zip") || mime.contains("compressed") { return "doc.zipper" }
        if mime.contains("spreadsheet") || mime.contains("csv") || mime.contains("excel") { return "tablecells" }
        if mime.hasPrefix("video/") { return "film" }
        if mime.hasPrefix("audio/") { return "waveform" }
        if mime.hasPrefix("text/calendar") || mime.contains("application/ics") {
            return "calendar"
        }
        return "doc"
    }
}

/// A plain-text message body. Web links and addresses in it are clickable
/// (`PlainTextLinks`): only http, https and mailto, and a link always shows
/// its own destination. Link runs carry Notion blue themselves; `.tint`
/// alone does not color them while text selection is on.
private struct PlainTextBody: View {
    let text: String
    let fontScale: Double

    var body: some View {
        Text(PlainTextLinks.attributed(text))
            .font(.system(size: 14.5 * fontScale))
            .lineSpacing(4)
            .textSelection(.enabled)
            .tint(Color.notionAccent)
            .environment(\.openURL, OpenURLAction { url in
                // Hand the link to the system, as the HTML body does; never
                // navigate inside the app. Anything off the allow-list is inert.
                if let external = PlainTextLinks.externalURL(for: url) {
                    NSWorkspace.shared.open(external)
                }
                return .handled
            })
    }
}

private struct MessageAttachmentChip: View {
    let filename: String
    let sizeBytes: Int
    let iconName: String
    let onQuickLook: () -> Void
    let onSave: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: MessageAttachmentChipLayout.regionSpacing) {
            Button(action: onQuickLook) {
                let insets = MessageAttachmentChipLayout.previewHitInsets()
                HStack(spacing: MessageAttachmentChipLayout.iconTextSpacing) {
                    Image(systemName: iconName)
                        .font(.system(size: 20))
                        .foregroundStyle(Color.stable(for: filename))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(filename)
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(sizeBytes),
                                                       countStyle: .file))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, insets.leading)
                .padding(.trailing, insets.trailing)
                .padding(.vertical, insets.vertical)
                .frame(minHeight: MessageAttachmentChipLayout.chipMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Quick Look — Esc closes the preview")

            Button(action: onQuickLook) {
                Image(systemName: "eye")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, MessageAttachmentChipLayout.verticalPadding)
                    .padding(.horizontal, MessageAttachmentChipLayout.actionInnerPadding)
                    .frame(minHeight: MessageAttachmentChipLayout.chipMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Quick Look")

            Button(action: onSave) {
                let insets = MessageAttachmentChipLayout.saveHitInsets()
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
                    .padding(.vertical, insets.vertical)
                    .frame(minHeight: MessageAttachmentChipLayout.chipMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Save As… (you choose where)")
        }
        // Nested chips: flat fill only. Elevation lives on the
        // parent MessageCard so we don't stack soft shadows.
        .background(Color.secondary.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: MessageAttachmentChipLayout.cornerRadius))
        .contextMenu {
            Button("Quick Look", action: onQuickLook)
            Button("Open", action: onOpen)
            Button("Save As…", action: onSave)
        }
    }
}

// MARK: - Matching Gmail filters (per message)

/// Collapsible disclosure under an expanded message listing the account's
/// Gmail filters whose criteria match this message. Loads filters lazily
/// via `MailStore.ensureFiltersLoaded`; hidden when none match or filters
/// aren't readable yet (scope / empty account).
private struct MatchingFiltersSection: View {
    @Environment(MailStore.self) var store
    let message: Message
    var fontScale: Double = 1.0
    @State private var expanded = false

    private var matches: [GFilter] {
        store.matchingFilters(for: message)
    }

    private var isLoading: Bool {
        store.filtersLoading.contains(message.accountId)
            && store.filtersByAccount[message.accountId] == nil
    }

    var body: some View {
        Group {
            if !matches.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeOut(duration: 0.1)) { expanded.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "line.3.horizontal.decrease")
                                .font(.system(size: 11 * fontScale))
                            Text(matches.count == 1
                                 ? "1 matching filter"
                                 : "\(matches.count) matching filters")
                                .font(.system(size: 12 * fontScale, weight: .medium))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9 * fontScale, weight: .semibold))
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(expanded
                          ? "Hide matching Gmail filters"
                          : "Show Gmail filters that match this message")

                    if expanded {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(matches) { filter in
                                GmailFilterSentenceRow(
                                    filter: filter,
                                    accountId: message.accountId,
                                    compact: true)
                            }
                            Button("Edit filters in Gmail…") {
                                if let url = GmailWebLinks.filtersSettingsURL(
                                    accountEmail: message.accountId) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .font(.system(size: 11 * fontScale))
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 2)
                        .transition(.opacity)
                    }
                }
                .padding(.top, 6)
            } else if isLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Checking filters…")
                        .font(.system(size: 11 * fontScale))
                        .foregroundStyle(.tertiary)
                }
                .padding(.top, 4)
            }
        }
        .task(id: message.accountId) {
            await store.ensureFiltersLoaded(for: message.accountId)
        }
    }
}

/// Sandboxed HTML rendering: page JavaScript disabled; remote images blocked
/// by a WebKit content rule plus CSP unless the user opts in (per message or
/// Settings → Appearance default).
/// Sizes itself to its content. External links open in the default browser.
///
/// Web views are drawn from `HTMLWebViewPool` (recycle + shared ephemeral
/// store + optional pre-rendered neighbors) so expanding/collapsing cards and
/// up/down thread browses do not thrash WKWebView creation.
///
/// Content swaps keep the outgoing painted view visible until the incoming
/// view has painted (or is a pre-rendered claim). Settled heights are cached
/// per `contentID` so re-open does not reflow after paint. Transitions are a
/// short opacity fade (≤0.1s) or none — never a slide.
///
/// Height updates come from a `ResizeObserver` + image load/error handlers
/// (`HTMLBodyLayout`) posting to a `WKScriptMessageHandler`, not a fixed
/// multi-second poll. Blocked/failed images keep capped authored dimensions
/// so table-based transactional layouts do not collapse under Ask policy.
struct HTMLBodyView: NSViewRepresentable {
    /// Stable O(1)-sized identity supplied by the message card. Never derive
    /// this by hashing the untrusted, potentially multi-megabyte HTML string.
    let contentID: String
    let html: String
    /// Pre-assembled document from `ThreadDetailRepository` (CSP + CSS already
    /// injected). When present, render skips `HTMLBodyDocument.assemble`.
    var preassembledDocument: String? = nil
    /// Prep documents for `html` at this font scale, when the card has them.
    /// With no `preassembledDocument` (allowed variant not memoized yet), the
    /// coordinator builds through these off-main so the memo fills for the
    /// next mount. Never read on the main actor beyond passing it along.
    var documents: MessageHTMLDocuments? = nil
    /// Which variant of `documents` `html` is (authored head vs full body).
    var documentIsAuthored: Bool = false
    let allowRemoteImages: Bool
    var fontScale: Double = 1.0
    @Binding var height: CGFloat
    /// Fired when the body becomes visible at its measured height.
    var onRevealed: (() -> Void)? = nil
    /// Fired once the first stable height for the current document is known
    /// (ResizeObserver settle). Used to arm neighbor pre-renders.
    var onSettled: (() -> Void)? = nil

    /// Cross-fade when swapping painted WebViews. Project style: fade only,
    /// never a slide; keep well under 100ms.
    private static let swapFadeDuration: TimeInterval = 0.08

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let key = HTMLBodyLoadKey(contentID: contentID, allowRemoteImages: allowRemoteImages,
                                  fontScale: fontScale)
        let coordinator = context.coordinator
        if coordinator.loadedKey == key, let measured = coordinator.measuredSize,
           abs(measured.width - width) <= 1 {
            return CGSize(width: width, height: measured.height)
        }
        if coordinator.current != nil, coordinator.loadedKey != key || coordinator.replacingVisibleBody {
            return CGSize(width: width, height: height)
        }
        let cached = HTMLBodyHeightCacheStore.height(for: key, width: width)
        return CGSize(width: width, height: cached ?? height)
    }

    private final class BodyContainer: NSView {
        var didResize: (() -> Void)?

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            HTMLBodyPreparation.noteBody(width: newSize.width, in: window)
            didResize?()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            didResize?()
        }
    }

    func makeNSView(context: Context) -> NSView {
        let container = BodyContainer(frame: .zero)
        container.didResize = { [weak coordinator = context.coordinator] in
            coordinator?.adoptPreparedView()
            coordinator?.revealWhenSized()
        }
        container.wantsLayer = true
        context.coordinator.container = container
        context.coordinator.onRevealed = onRevealed
        context.coordinator.onSettled = onSettled

        let heightBinding = _height
        context.coordinator.setHeight = { heightBinding.wrappedValue = $0 }
        let key = HTMLBodyLoadKey(
            contentID: contentID,
            allowRemoteImages: allowRemoteImages,
            fontScale: fontScale)
        context.coordinator.loadedKey = key

        if let ready = HTMLWebViewPool.claimPrerendered(for: key) {
            context.coordinator.attach(
                ready, in: container)
            context.coordinator.beginRender(
                byteCount: html.utf8.count,
                variant: contentID.hasSuffix(":authored") ? "authored" : "full",
                prerenderHit: true)
            context.coordinator.revealWhenSized()
            context.coordinator.acceptsHeightReports = true
            context.coordinator.installLayoutAndMeasure(ready)
        } else {
            let webView = HTMLWebViewPool.dequeue()
            context.coordinator.attach(
                webView, in: container)
            context.coordinator.beginRender(
                byteCount: html.utf8.count,
                variant: contentID.hasSuffix(":authored") ? "authored" : "full",
                prerenderHit: false)
            context.coordinator.loadDocument(
                html: html, preassembled: preassembledDocument,
                documents: documents, authored: documentIsAuthored,
                allowRemoteImages: allowRemoteImages,
                fontScale: fontScale, in: webView)
        }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        context.coordinator.container = container
        context.coordinator.onRevealed = onRevealed
        context.coordinator.onSettled = onSettled
        // Refresh the binding callback even when the document identity did not
        // change. Capture the Binding only — capturing `self` retains `html`.
        let heightBinding = _height
        context.coordinator.setHeight = { heightBinding.wrappedValue = $0 }

        let key = HTMLBodyLoadKey(
            contentID: contentID,
            allowRemoteImages: allowRemoteImages,
            fontScale: fontScale)
        guard context.coordinator.loadedKey != key else { return }

        context.coordinator.loadedKey = key
        context.coordinator.beginRender(
            byteCount: html.utf8.count,
            variant: contentID.hasSuffix(":authored") ? "authored" : "full",
            prerenderHit: false)

        if let ready = HTMLWebViewPool.claimPrerendered(for: key) {
            context.coordinator.swap(
                to: ready, alreadyPainted: true, html: html,
                preassembled: preassembledDocument,
                documents: documents, authored: documentIsAuthored,
                allowRemoteImages: allowRemoteImages, fontScale: fontScale)
        } else {
            let incoming = HTMLWebViewPool.dequeue()
            context.coordinator.swap(
                to: incoming, alreadyPainted: false, html: html,
                preassembled: preassembledDocument,
                documents: documents, authored: documentIsAuthored,
                allowRemoteImages: allowRemoteImages, fontScale: fontScale)
        }
    }

    static func dismantleNSView(_ container: NSView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var loadedKey: HTMLBodyLoadKey?
        var setHeight: ((CGFloat) -> Void)?
        var onRevealed: (() -> Void)?
        var onSettled: (() -> Void)?
        weak var container: NSView?
        private(set) var current: PassthroughWebView?
        /// `current` is still parked in the reading window.
        private var waitsForContainer = false
        private var incoming: PassthroughWebView?
        private var loadToken = UUID()
        private var heightStability = HTMLHeightStability()
        private var heightUpdateCount = 0
        private var renderInterval: PerfMetrics.Interval?
        private var renderTimeout: DispatchWorkItem?
        var acceptsHeightReports = false
        private var navigationGate = HTMLNavigationIdentityGate()
        private var pendingReveal = false
        private var prerenderHit = false
        var replacingVisibleBody: Bool { incoming != nil && current != nil }
        private(set) var measuredSize: CGSize?
        private var settledNotified = false
        /// Bumped on every swap/dismantle so an in-flight fade completion
        /// from a superseded swap cannot recycle views or promote `current`.
        private var swapGeneration = 0
        /// Bumped per `loadDocument` / dismantle so an off-main assembly that
        /// finishes after the card moved on never navigates a reused view.
        private var assembleGeneration = 0
        func attach(_ webView: PassthroughWebView, in container: NSView) {
            webView.navigationDelegate = self
            webView.installHeightHandler(self)
            webView.setValue(false, forKey: "drawsBackground")
            // A painted view that leaves its window, or changes size, is blank
            // for a frame. Leave it where it waits until this container is in
            // the window at its final size.
            waitsForContainer = webView.window != nil
            if !waitsForContainer {
                webView.frame = container.bounds
                webView.autoresizingMask = [.width, .height]
            }
            // A prerender can have a different width too. Reveal only when
            // SwiftUI has applied this document's actual measured height.
            webView.alphaValue = 0
            if !waitsForContainer { container.addSubview(webView) }
            current = webView
            pendingReveal = true
        }

        func adoptPreparedView() {
            guard waitsForContainer, let current, let container,
                  container.window != nil,
                  container.bounds.width > 0, container.bounds.height > 1 else { return }
            waitsForContainer = false
            container.addSubview(current)
            current.frame = container.bounds
            current.autoresizingMask = [.width, .height]
        }

        /// Keep outgoing content visible until `next` is painted (or already is).
        /// Stop height reporting and return a view to the pool. Always runs
        /// teardown so freeze globals / ResizeObserver cannot linger on a
        /// recycled view (Fable #8 — was previously only on `current` dismantle).
        private func recycle(_ webView: PassthroughWebView,
                             removeFromHierarchy: Bool = false) {
            webView.navigationDelegate = nil
            webView.evaluateJavaScript(
                HTMLBodyLayout.teardownJS, completionHandler: nil)
            webView.removeHeightHandlerIfNeeded()
            if removeFromHierarchy {
                webView.removeFromSuperview()
            }
            HTMLWebViewPool.recycle(webView)
        }

        func swap(to next: PassthroughWebView, alreadyPainted: Bool,
                  html: String, preassembled: String? = nil,
                  documents: MessageHTMLDocuments? = nil, authored: Bool = false,
                  allowRemoteImages: Bool, fontScale: Double) {
            swapGeneration &+= 1
            // Invalidate any off-main assembly aimed at the outgoing view. A
            // pre-render hit does not call loadDocument, and the pool can hand
            // the outgoing view back to this coordinator before the stale
            // assembly lands, which would load the old body over the new one.
            assembleGeneration &+= 1
            guard let container else {
                recycle(next)
                return
            }
            // Abandon any in-flight incoming load.
            if let abandoned = incoming, abandoned !== current {
                recycle(abandoned)
            }
            incoming = next
            next.navigationDelegate = self
            next.installHeightHandler(self)
            next.setValue(false, forKey: "drawsBackground")
            next.frame = container.bounds
            next.autoresizingMask = [.width, .height]
            // Stay invisible until first paint so the outgoing body never blanks.
            // Also covers stolen pre-renders still holding foreign DOM.
            next.alphaValue = 0
            container.addSubview(next, positioned: .above, relativeTo: current)
            pendingReveal = true
            settledNotified = false

            if alreadyPainted {
                revealWhenSized()
                acceptsHeightReports = true
                installLayoutAndMeasure(next)
            } else {
                loadDocument(
                    html: html, preassembled: preassembled,
                    documents: documents, authored: authored,
                    allowRemoteImages: allowRemoteImages,
                    fontScale: fontScale, in: next)
            }
        }

        func beginRender(byteCount: Int, variant: String, prerenderHit: Bool) {
            finishRender(reason: "superseded")
            acceptsHeightReports = false
            navigationGate.reset()
            heightStability.reset()
            settledNotified = false
            heightUpdateCount = 0
            self.prerenderHit = prerenderHit
            measuredSize = nil
            renderInterval = PerfMetrics.begin(
                .openHTML,
                meta: "bytes=\(byteCount) variant=\(variant) prerender=\(prerenderHit ? 1 : 0)")

        }

        private func armRenderTimeout() {
            renderTimeout?.cancel()
            let timeout = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.revealIncoming(animated: false)
                self.finishRender(reason: "timeout")
            }
            renderTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timeout)
        }

        func loadDocument(html: String, preassembled: String? = nil,
                          documents: MessageHTMLDocuments? = nil,
                          authored: Bool = false,
                          allowRemoteImages: Bool,
                          fontScale: Double, in webView: WKWebView) {
            assembleGeneration &+= 1
            let csp = HTMLBodyCSP.metaTag(allowRemoteImages: allowRemoteImages)
            let css = HTMLBodyDarkMode.injectedCSS(fontScale: fontScale)
            let trustedFallback = {
                HTMLBodyDocument.trustedWrapper(
                    html: html, cspMeta: csp, styleCSS: css)
            }
            // Common path: the repository (or CID prep) already assembled it.
            if let preassembled {
                load(document: preassembled, trustedFallback: trustedFallback,
                     allowRemoteImages: allowRemoteImages, in: webView)
                return
            }
            // Fallback (allowed variant not memoized yet, font-scale
            // mismatch, oversized after explicit approve, no prep): assemble
            // off the main actor — this is whole-body string work, MBs for
            // CID-inlined mail. Prefer the prep's memo so the next mount of
            // this card is a lookup. The view stays hidden until its first
            // height report, so the extra hop shows no blank frame.
            let generation = assembleGeneration
            let docs = documents
            Task { @MainActor [weak self, weak webView] in
                let document = await Task.detached(priority: .userInitiated) {
                    () -> String in
                    if let docs, let built = docs.document(
                        authored: authored, allowRemoteImages: allowRemoteImages) {
                        return built
                    }
                    return HTMLBodyDocument.assemble(
                        html: html, cspMeta: csp, styleCSS: css)
                }.value
                guard let self, let webView,
                      self.assembleGeneration == generation,
                      webView === self.incoming || webView === self.current
                else { return }
                self.load(document: document, trustedFallback: trustedFallback,
                          allowRemoteImages: allowRemoteImages, in: webView)
            }
        }

        /// Apply/remove the network-level remote-image rule before navigating.
        /// A generation token prevents a late compile callback from mutating a
        /// recycled view or superseding a newer Load-images request.
        ///
        /// The rule list is compiled once at app launch (`prepareAtLaunch`);
        /// the common path installs the cached list synchronously so message
        /// opens never wait on WebKit compilation.
        func load(document: String, trustedFallback: @escaping () -> String,
                  allowRemoteImages: Bool, in webView: WKWebView) {
            let token = UUID()
            loadToken = token
            let controller = webView.configuration.userContentController
            controller.removeAllContentRuleLists()

            if allowRemoteImages {
                startNavigation(webView, document: document)
                return
            }

            if let ready = HTMLRemoteImageBlocker.preparedRuleList {
                controller.add(ready)
                startNavigation(webView, document: document)
                return
            }

            HTMLRemoteImageBlocker.ruleList { [weak self, weak webView] ruleList in
                guard let self, let webView, self.loadToken == token else { return }
                let controller = webView.configuration.userContentController
                controller.removeAllContentRuleLists()
                if let ruleList {
                    controller.add(ruleList)
                    self.startNavigation(webView, document: document)
                } else {
                    // Compilation is expected to be infallible for the static
                    // rule, but privacy fails closed if WebKit rejects it.
                    self.startNavigation(webView, document: trustedFallback())
                }
            }
        }

        private func startNavigation(_ webView: WKWebView, document: String) {
            let navigation = webView.loadHTMLString(document, baseURL: nil)
            navigationGate.didStart(navigation)
        }

        /// Drop height callbacks and recycle live views when the representable
        /// leaves the hierarchy.
        func dismantle() {
            swapGeneration &+= 1
            assembleGeneration &+= 1
            loadToken = UUID()
            loadedKey = nil
            setHeight = nil
            onRevealed = nil
            onSettled = nil
            acceptsHeightReports = false
            navigationGate.reset()
            finishRender(reason: "detached")
            heightStability.reset()
            pendingReveal = false
            waitsForContainer = false

            if let incoming, incoming !== current {
                recycle(incoming)
            }
            incoming = nil
            if let current {
                recycle(current)
            }
            self.current = nil
            container = nil
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard navigationGate.accepts(navigation), webView === (incoming ?? current) else { return }
            acceptsHeightReports = true
            armRenderTimeout()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigationGate.accepts(navigation) else { return }
            // Only the active incoming (or sole current) navigation counts.
            guard webView === incoming || (incoming == nil && webView === current)
            else { return }
            // Primary contrast pass runs as WKUserScript at document-end
            // (WebViewPool) for every navigation, including recycled views.
            acceptsHeightReports = true
            if measuredSize == nil { installLayoutAndMeasure(webView) }
        }

        func installLayoutAndMeasure(_ webView: WKWebView) {
            // Start the fallback only once this view owns the navigated document.
            armRenderTimeout()
            let generation = swapGeneration
            webView.evaluateJavaScript(HTMLBodyLayout.installLayoutAndMeasureJS) { [weak self] result, _ in
                guard let self, self.swapGeneration == generation else { return }
                self.applyMeasuredHeight(result, from: webView)
            }
        }

        private func applyMeasuredHeight(_ result: Any?, from webView: WKWebView? = nil) {
            guard acceptsHeightReports else { return }
            // During a double-buffered swap the coordinator's load key is
            // already the incoming document's, so only the incoming view may
            // publish or cache heights — the outgoing view's ResizeObserver
            // would poison the new card's frame and height cache.
            guard let webView, webView === (incoming ?? current), webView.bounds.width > 0 else { return }
            // WebKit sends asynchronously. A queued report for the old column
            // width must never become the cached height for the new one.
            guard let report = result as? [String: NSNumber],
                  let h = report["height"], let w = report["width"],
                  h.doubleValue > 0, abs(w.doubleValue - webView.bounds.width) <= 1 else { return }
            let rawHeight = CGFloat(truncating: h)
            if let previous = measuredSize, abs(previous.width - w.doubleValue) > 1 {
                heightStability.reset()
            }

            // Floor + hard ceiling (mirrors JS). Pathological markup or a
            // residual measure↔frame feedback loop must not grow the card
            // without bound (infinite scroll in the reading pane).
            let height = HTMLBodyLayout.clampContentHeight(rawHeight)
            let wasLatched = heightStability.latchedHeight != nil
            let observation = heightStability.observe(height)
            measuredSize = CGSize(width: webView.bounds.width, height: observation.height)
            if observation.shouldPublish {
                heightUpdateCount += 1
                let published = observation.height
                let generation = swapGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.swapGeneration == generation else { return }
                    self.setHeight?(published)
                    // Writing an equal height invalidates nothing, but the
                    // frame may still come from an older cached height. Ask
                    // for a new size, or the body stays hidden until the
                    // render timeout.
                    if let container = self.container,
                       abs(container.bounds.height - published) > 1 {
                        container.invalidateIntrinsicContentSize()
                    }
                }
            }
            if observation.isStable, let key = loadedKey {
                HTMLBodyHeightCacheStore.store(observation.height, for: key, width: webView.bounds.width)
            }
            revealWhenSized()
            if observation.isStable, !pendingReveal {
                let latchedNow = heightStability.latchedHeight != nil
                finishRender(reason: !wasLatched && latchedNow
                             ? "oscillation-latched" : "stable")
                notifySettledIfNeeded()
            }
        }

        func revealWhenSized() {
            guard pendingReveal, !waitsForContainer, let container else { return }
            if prerenderHit, measuredSize == nil, let key = loadedKey,
               let cached = HTMLBodyHeightCacheStore.height(for: key, width: container.bounds.width),
               abs(container.bounds.height - cached) <= 1 {
                revealIncoming(animated: false)
                return
            }
            guard let measuredSize,
                  abs(container.bounds.width - measuredSize.width) <= 1,
                  abs(container.bounds.height - measuredSize.height) <= 1 else { return }
            revealIncoming(animated: incoming != nil)
            if heightStability.stableSamples >= heightStability.requiredStableSamples {
                finishRender(reason: "stable")
                notifySettledIfNeeded()
            }
        }

        private func revealIncoming(animated: Bool) {
            guard pendingReveal else { return }
            guard let container else { return }
            let next = incoming ?? current
            guard let next else { return }
            pendingReveal = false
            // Next turn: this runs inside a layout pass.
            DispatchQueue.main.async { [weak self] in self?.onRevealed?() }

            let previous = (next === incoming) ? current : nil
            if next.superview == nil {
                next.frame = container.bounds
                next.autoresizingMask = [.width, .height]
                container.addSubview(next, positioned: .above, relativeTo: previous)
            }

            let gen = swapGeneration
            let finishSwap = { [weak self] in
                guard let self, self.swapGeneration == gen else { return }
                if let previous, previous !== next {
                    self.recycle(previous, removeFromHierarchy: true)
                }
                next.alphaValue = 1
                self.current = next
                if self.incoming === next {
                    self.incoming = nil
                }
            }

            if animated, previous != nil {
                next.alphaValue = 0
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = HTMLBodyView.swapFadeDuration
                    ctx.allowsImplicitAnimation = true
                    next.animator().alphaValue = 1
                }, completionHandler: finishSwap)
            } else {
                next.alphaValue = 1
                finishSwap()
            }
        }

        private func notifySettledIfNeeded() {
            guard !settledNotified else { return }
            settledNotified = true
            let callback = onSettled
            DispatchQueue.main.async { callback?() }
        }

        private func finishRender(reason: String) {
            renderTimeout?.cancel()
            renderTimeout = nil
            guard let interval = renderInterval else { return }
            renderInterval = nil
            interval.end(extraMeta: "heightUpdates=\(heightUpdateCount) \(reason)")
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                     withError error: Error) {
            guard navigationGate.accepts(navigation) else { return }
            guard webView === incoming || (incoming == nil && webView === current) else { return }
            acceptsHeightReports = false
            // Don't leave a blank new view on top of good content.
            if let incoming, incoming === webView, current != nil {
                recycle(incoming, removeFromHierarchy: true)
                self.incoming = nil
                pendingReveal = false
            }
            finishRender(reason: "navigationError")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            guard navigationGate.accepts(navigation) else { return }
            guard webView === incoming || (incoming == nil && webView === current) else { return }
            acceptsHeightReports = false
            if let incoming, incoming === webView, current != nil {
                recycle(incoming, removeFromHierarchy: true)
                self.incoming = nil
                pendingReveal = false
            }
            finishRender(reason: "provisionalError")
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == HTMLBodyLayout.heightHandlerName else { return }
            let webView = message.webView
            applyMeasuredHeight(message.body, from: webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url

            // A user clicking a link is handed to the OS (real browser / mail
            // client); we never navigate the message pane itself. A crafted
            // file:// or app-scheme link stays inert. Schemeless hrefs that
            // WebKit resolved against about:blank (baseURL is nil) are
            // recovered to https:// when they look like a real host — see
            // ExternalLinkRecovery.
            if navigationAction.navigationType == .linkActivated {
                if let external = ExternalLinkRecovery.recoveredExternalURL(from: url) {
                    NSWorkspace.shared.open(external)
                }
                decisionHandler(.cancel)
                return
            }

            // Default-deny for everything else. The only navigation an email is
            // allowed to perform is the synthetic initial document load from
            // loadHTMLString (URL is nil or about:blank). This blocks
            // meta-refresh, form submission, JS/redirect, and iframe loads —
            // all of which would otherwise let crafted HTML reach the network
            // (defeating remote-image blocking) or replace the body with a
            // phishing page. Remote images, when opted in, are resource loads,
            // not navigations, so they are unaffected.
            let scheme = url?.scheme?.lowercased()
            if url == nil || scheme == "about" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}
