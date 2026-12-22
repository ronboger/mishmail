import Foundation
import SwiftUI
import AppKit
import GRDB

extension MailStore {
    // MARK: - Sending

    /// A composed message waiting out the undo-send window.
    struct PendingSend {
        /// Gmail API mailbox (OAuth account) — owns the threadId for replies.
        let accountId: String
        /// Address written in From: (primary or send-as of `accountId`).
        /// Empty means the primary (`accountId`).
        var fromEmail: String = ""
        let to: String
        let cc: String
        let bcc: String
        let subject: String
        let body: String
        let replyTo: Message?
        let forward: Bool
        /// Gmail Forward all — restored into the compose banner; HTML upgrade
        /// still re-detects from the body package if this is wrong/missing.
        var forwardAll: Bool = false
        let attachments: [MIMEBuilder.Attachment]
        let replacingDraft: Message?
        /// Stable across the undo window and any offline/scheduled replay.
        var messageId: String = MIMEBuilder.makeMessageID()
        /// Message-ID of an earlier attempt that may have reached Gmail;
        /// empty when there was none (see `ResendPolicy`).
        var attemptedMessageId: String = ""

        private var content: ResendPolicy.Content {
            .init(from: effectiveFromEmail, to: to, cc: cc, bcc: bcc,
                  subject: subject, body: body, attachments: attachments)
        }

        /// Carry the identity of the message this one was restored from, so
        /// an earlier attempt is still checked before this one goes out.
        mutating func continueSend(of restored: PendingSend) {
            messageId = ResendPolicy.messageId(
                restored: restored.messageId, freshId: messageId,
                contentChanged: content != restored.content)
            attemptedMessageId = restored.attemptedMessageId
        }

        /// Effective From identity email.
        var effectiveFromEmail: String {
            fromEmail.isEmpty ? accountId : fromEmail
        }

        var restoredCompose: ComposeRequest {
            ComposeRequest(replyTo: replyTo, forward: forward, forwardAll: forwardAll,
                           editDraft: replacingDraft, restore: self)
        }

        func scheduled(at date: Date) -> ScheduledSend {
            ScheduledSend(
                id: nil, accountId: accountId, fromEmail: effectiveFromEmail,
                toHeader: to, ccHeader: cc,
                bccHeader: bcc, subject: subject, body: body, sendAt: date,
                replyToMessageId: replyTo?.id, forward: forward,
                replacingDraftId: replacingDraft?.id,
                attachmentsJSON: ScheduledSend.encodeAttachments(attachments),
                createdAt: Date(), messageId: messageId,
                attemptedMessageId: attemptedMessageId)
        }
    }

    /// Queue a message: it actually sends after `undoSendWindow` unless undone.
    func queueSend(_ pending: PendingSend) {
        guard !demoMode else {
            showNotice("Sending is disabled in the demo inbox")
            return
        }
        // A second send flushes the first immediately — one window at a time.
        if let previous = takePendingSend() {
            Task { await self.performSend(previous) }
        }
        setPendingDraftSuppressed(pending.replacingDraft, suppressed: true)
        undoTimer?.invalidate()
        undoTimer = nil
        triageUndo = nil
        let id = UUID()
        let undo = UndoAction(id: id, label: "Sending…") { [weak self] in
            guard self?.sendWindow?.undo.id == id else { return }
            self?.cancelPendingSend()
        }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.undoSendWindow,
                                         repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sendWindow?.undo.id == id else { return }
                await self.flushPendingSend()
            }
        }
        sendWindow = SendWindow(message: pending, undo: undo, timer: timer)
    }

    /// Undo: pull the message back into compose, nothing sent.
    func cancelPendingSend() {
        guard let p = takePendingSend() else { return }
        setPendingDraftSuppressed(p.replacingDraft, suppressed: false)
        composeRequest = p.restoredCompose
    }

    /// Send the queued message now (window elapsed, or the app is quitting).
    func flushPendingSend() async {
        guard let p = takePendingSend() else { return }
        await performSend(p)
    }

    private func takePendingSend() -> PendingSend? {
        let window = sendWindow
        window?.timer.invalidate()
        sendWindow = nil
        return window?.message
    }

    private enum SendOutcome {
        case sent
        /// No network, or no answer about an earlier attempt: the message
        /// waits in the schedule.
        case deferred(PendingSend, notice: String)
        /// Not sent; the message is back in compose with the reason.
        case failed
    }

    /// Undo window elapsed. Offline, the message moves to the Scheduled list
    /// as "waiting for connection" and goes out on reconnect — the composer
    /// does not reopen with an error the user can do nothing about.
    private func performSend(_ p: PendingSend) async {
        switch await attemptSend(p) {
        case .sent, .failed:
            break
        case .deferred(let waiting, let notice):
            queueSendForReconnect(waiting, notice: notice)
        }
    }

    /// A message with an earlier attempt of unknown outcome is looked up in
    /// Gmail first; one that was never attempted goes straight out.
    private func attemptSend(_ pending: PendingSend) async -> SendOutcome {
        var p = pending
        if !p.attemptedMessageId.isEmpty {
            switch ResendPolicy.action(after: await sentCheck(p), messageId: p.messageId,
                                       attemptedMessageId: p.attemptedMessageId) {
            case .deliver:
                break
            case .alreadySent:
                await finishAlreadySent(p)
                return .sent
            case .returnEdited:
                // Compose is gone at quit. The row brings the edited text
                // back after the next launch.
                if isShuttingDown {
                    return .deferred(p, notice: ResendPolicy.waitingNotice)
                }
                returnEditedSend(p)
                return .failed
            case .wait(let hold):
                if hold == .stopSweep {
                    isOffline = true
                    return .deferred(p, notice: OfflinePolicy.queuedSendNotice)
                }
                if hold == .hold(.signIn) { requireReauthorization(for: apiAccountId(for: p)) }
                return .deferred(p, notice: ResendPolicy.waitingNotice)
            }
        }
        do {
            try await deliver(p)
            return .sent
        } catch {
            p.attemptedMessageId = ResendPolicy.attemptedId(
                afterFailure: error, messageId: p.messageId, previous: p.attemptedMessageId)
            if OfflinePolicy.shouldDefer(error) {
                isOffline = true
                return .deferred(p, notice: OfflinePolicy.queuedSendNotice)
            }
            restoreFailedSend(p, error: error)
            return .failed
        }
    }

    /// Gmail already has this exact message. The attempt that delivered it
    /// threw before its cleanup, so the replaced draft is still there.
    private func finishAlreadySent(_ p: PendingSend) async {
        isOffline = false
        if let draft = p.replacingDraft { await deleteUnderlyingDraft(draft, silent: true) }
        setPendingDraftSuppressed(p.replacingDraft, suppressed: false)
        showNotice(ResendPolicy.alreadySentNotice)
        let account = apiAccountId(for: p)
        Task { await self.sync(accountId: account) }
    }

    /// The version from before the user's edit already arrived. Hand the
    /// edited text back as a new message; a second Send is then a decision.
    private func returnEditedSend(_ p: PendingSend) {
        var fresh = p
        fresh.messageId = MIMEBuilder.makeMessageID()
        fresh.attemptedMessageId = ""
        setPendingDraftSuppressed(p.replacingDraft, suppressed: false)
        lastError = ResendPolicy.returnedEditedMessage
        composeRequest = fresh.restoredCompose
    }

    /// Hand `p` to Gmail. Throws with nothing changed locally, so the caller
    /// decides where an unsent message waits.
    private func deliver(_ p: PendingSend) async throws {
        try await send(from: p.accountId, fromEmail: p.effectiveFromEmail,
                       to: p.to, cc: p.cc, bcc: p.bcc,
                       subject: p.subject, body: p.body, replyTo: p.replyTo,
                       forward: p.forward,
                       attachments: p.attachments, replacingDraft: p.replacingDraft,
                       messageId: p.messageId)
        isOffline = false
        setPendingDraftSuppressed(p.replacingDraft, suppressed: false)
        showNotice("Sent")
    }

    /// Bring a message Gmail would not take back into compose so nothing is
    /// lost. Replaces whatever the compose card holds — callers that can
    /// fail in the background must check the card is free first.
    private func restoreFailedSend(_ p: PendingSend, error: Error) {
        setPendingDraftSuppressed(p.replacingDraft, suppressed: false)
        lastError = "Send failed: \(error.localizedDescription)"
        composeRequest = p.restoredCompose
    }

    /// Mailbox whose Gmail API actually carries `p` — the same resolution
    /// `send` applies. The sent copy lives there, and an auth failure is
    /// that account's.
    private func apiAccountId(for p: PendingSend) -> String {
        SendIdentityResolver.apiAccountId(
            requested: p.accountId,
            replyAccountId: p.forward ? nil : p.replyTo?.accountId,
            draftAccountId: p.replacingDraft?.accountId)
    }

    /// Park a send that found no network: a scheduled row due *now*, which
    /// the reconnect flush and the poll backstop both pick up.
    private func queueSendForReconnect(_ p: PendingSend, notice: String) {
        let row = p.scheduled(at: Date())
        do {
            try db.write { db in try row.insert(db) }
        } catch {
            restoreFailedSend(p, error: error)
            return
        }
        reloadScheduledSends()
        // The scheduled row now owns this draft until it is sent, edited, or discarded.
        setPendingDraftSuppressed(p.replacingDraft, suppressed: false)
        showNotice(notice)
    }

    /// Update the local visibility before compose opens/closes. The underlying
    /// Gmail draft remains untouched until `send` commits after the Undo window.
    private func setPendingDraftSuppressed(_ draft: Message?, suppressed: Bool) {
        guard let draft else { return }
        if suppressed {
            pendingSendDraftIds.insert(draft.id)
        } else {
            pendingSendDraftIds.remove(draft.id)
        }
        applyDraftSuppression(threadHints: [draft.id: draft.threadId])
    }

    /// Recompute the hidden-draft sets from their two sources: the send in
    /// flight (`pendingSendDraftIds`) and the scheduled rows. Releasing one
    /// source never unhides a draft the other still owns — a message that
    /// went from the undo window to "waiting for connection" stays hidden.
    ///
    /// - Parameter threadHints: draft id → thread id for drafts the caller
    ///   holds in hand. Autosave can pass a fresh stand-in before the next
    ///   sync has inserted that row locally, so the table cannot be asked.
    private func applyDraftSuppression(threadHints: [String: String] = [:]) {
        let wanted = ScheduledDraftSuppression.suppressedDraftIds(
            pendingSendDraftIds: pendingSendDraftIds,
            scheduledDraftIds: scheduledSends.map(\.replacingDraftId))
        var threadByDraft = suppressedDraftThreadByMessageId
        var touchedThreads = Set(threadHints.values)
        for id in ScheduledDraftSuppression.staleThreadEntries(
            suppressed: wanted, threadByDraft: threadByDraft) {
            if let threadId = threadByDraft.removeValue(forKey: id) {
                touchedThreads.insert(threadId)
            }
        }
        let missing = ScheduledDraftSuppression.draftsMissingThread(
            suppressed: wanted, threadByDraft: threadByDraft)
        if !missing.isEmpty {
            var found = threadHints.filter { missing.contains($0.key) }
            let unknown = missing.subtracting(found.keys)
            if !unknown.isEmpty {
                let rows: [Row] = (try? db.read { db in
                    try Row.fetchAll(
                        db,
                        sql: """
                            SELECT id, threadId FROM message
                            WHERE id IN (\(unknown.map { _ in "?" }.joined(separator: ",")))
                            """,
                        arguments: StatementArguments(Array(unknown)))
                }) ?? []
                for row in rows { found[row["id"]] = row["threadId"] }
            }
            for (id, threadId) in found {
                threadByDraft[id] = threadId
                touchedThreads.insert(threadId)
            }
        }
        // Suppression is applied to the payload the repository *returns*, never
        // baked into what it caches, so this invalidates no content revision.
        // Both sets are published — the open pane re-reads off them and hits
        // the same warm entry. Assign only on change: every reload of the
        // scheduled rows comes through here.
        if threadByDraft != suppressedDraftThreadByMessageId {
            suppressedDraftThreadByMessageId = threadByDraft
        }
        if wanted != suppressedDraftMessageIds {
            suppressedDraftMessageIds = wanted
        }
        for threadId in touchedThreads {
            _ = refreshDraftThreadSuppression(threadId)
        }
    }

    /// Drafts is thread-based, but suppression is message-based. Hide a row
    /// only when the thread has drafts and every one is pending; an unrelated
    /// sibling draft must remain reachable during another draft's Undo window.
    private func refreshDraftThreadSuppression(_ threadId: String) -> Bool {
        let draftIds: [String] = (try? db.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT id
                    FROM message
                    WHERE threadId = ?
                      AND (' ' || labelIds || ' ') LIKE '% DRAFT %'
                    """,
                arguments: [threadId])
        }) ?? []
        // Autosave may hand queueSend a fresh draft stand-in before the next
        // mailbox sync has inserted that row locally. Include pending IDs from
        // the in-memory map so a lone fresh draft still hides its Drafts row.
        let pendingDraftIds = suppressedDraftThreadByMessageId.compactMap {
            $0.value == threadId ? $0.key : nil
        }
        let knownDraftIds = Array(Set(draftIds).union(pendingDraftIds))
        let shouldSuppress = PendingDraftVisibility.suppressesThread(
            draftMessageIds: knownDraftIds,
            suppressing: suppressedDraftMessageIds)
        if shouldSuppress {
            return suppressedDraftThreadIds.insert(threadId).inserted
        }
        return suppressedDraftThreadIds.remove(threadId) != nil
    }

    // MARK: - Scheduled sends (send later)


    func reloadScheduledSends() {
        scheduledSends = (try? db.read {
            try ScheduledSend.order(Column("sendAt")).fetchAll($0)
        }) ?? []
        let holds = ScheduledSendPolicy.prune(scheduledSendHolds,
                                              keeping: scheduledSends.compactMap(\.id))
        if holds != scheduledSendHolds { scheduledSendHolds = holds }
        // Each row hides the draft it was composed from; a row that is gone
        // (edited, discarded, sent, restored to compose) releases it.
        applyDraftSuppression()
        armScheduledSendTimer()
    }

    /// The due-sweep is talking to Gmail about this row right now. Pulling
    /// it into compose (or into the undo-send window) at that moment would
    /// let the same message go out twice, so the row actions wait it out.
    private func isScheduledSendInFlight(_ s: ScheduledSend) -> Bool {
        guard let id = s.id, id == scheduledSendInFlightRowId else { return false }
        showNotice("This message is being sent right now")
        return true
    }

    /// Persist a composed message to go out at `date`. Survives relaunch;
    /// anything overdue sends on next launch.
    func scheduleSend(_ p: PendingSend, at date: Date, retiringLocalID: Int64?) -> Bool {
        guard !demoMode else {
            showNotice("Scheduled sending is disabled in the demo inbox")
            return false
        }
        let row = p.scheduled(at: date)
        do {
            try db.write { db in
                try row.insert(db)
                if let retiringLocalID { _ = try LocalDraft.deleteOne(db, key: retiringLocalID) }
            }
        } catch {
            lastError = "Couldn’t schedule this message: \(error.localizedDescription)"
            return false
        }
        if let retiringLocalID {
            if composingLocalDraftId == retiringLocalID { composingLocalDraftId = nil }
            reloadLocalDrafts()
        }
        reloadScheduledSends()
        // The autosaved draft may not be in the message table yet; hand over
        // its thread so the Drafts row hides as well as the draft card.
        if let draft = p.replacingDraft {
            applyDraftSuppression(threadHints: [draft.id: draft.threadId])
        }
        showNotice("Scheduled — sends \(SendSchedule.describe(date))")
        return true
    }

    /// Pull a scheduled message back into compose (nothing is lost).
    func editScheduledSend(_ s: ScheduledSend) {
        guard let row = takeScheduledSend(s) else { return }
        composeRequest = pendingSend(from: row).restoredCompose
    }

    /// Skip the wait: goes through the normal undo-send window. A row the
    /// sweep already tried is looked up in Gmail first (`attemptSend`).
    func sendScheduledNow(_ s: ScheduledSend) {
        guard let row = takeScheduledSend(s) else { return }
        queueSend(pendingSend(from: row))
    }

    func discardScheduledSend(_ s: ScheduledSend) {
        if takeScheduledSend(s) != nil { showNotice("Scheduled message discarded") }
    }

    /// Only hand off a message after claiming its durable queue row.
    private func takeScheduledSend(_ s: ScheduledSend) -> ScheduledSend? {
        guard !isScheduledSendInFlight(s), let id = s.id else { return nil }
        do {
            let removed = try db.write { db in try ScheduledSend.take(db, id: id) }
            reloadScheduledSends()
            return removed
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    private func pendingSend(from s: ScheduledSend) -> PendingSend {
        // The referenced messages may have been pruned since; threading
        // headers then simply fall away. Bodies live off-row (v24) — use
        // messageBody so ReplyComposer/ForwardComposer can still match the
        // quote and emit Gmail-style HTML.
        let replyTo = s.replyToMessageId.flatMap { messageBody(id: $0) }
        let draft = s.replacingDraftId.flatMap { messageBody(id: $0) }
        let messageId = s.messageId.isEmpty ? MIMEBuilder.makeMessageID() : s.messageId
        if s.messageId.isEmpty, let id = s.id {
            try? db.write { db in
                try db.execute(
                    sql: "UPDATE scheduledSend SET messageId = ? WHERE id = ?",
                    arguments: [messageId, id])
            }
        }
        return PendingSend(accountId: s.accountId, fromEmail: s.effectiveFromEmail,
                           to: s.toHeader, cc: s.ccHeader,
                           bcc: s.bccHeader, subject: s.subject, body: s.body,
                           replyTo: replyTo, forward: s.forward,
                           attachments: s.attachments, replacingDraft: draft,
                           messageId: messageId,
                           attemptedMessageId: s.attemptedMessageId)
    }

    private func armScheduledSendTimer() {
        scheduledSendTimer?.invalidate()
        scheduledSendTimer = nil
        // A due row stays put when the send found no network (or is held
        // for sign-in / a retry), so the 1s floor would re-arm this timer
        // once a second for as long as that lasts.
        let holds = scheduledSendHolds
        let rows = scheduledSends.map { row in
            (sendAt: row.sendAt, held: row.id.map { holds[$0] != nil } ?? false)
        }
        guard let delay = ScheduledSendPolicy.timerDelay(rows: rows, isOffline: isOffline) else {
            return
        }
        scheduledSendTimer = Timer.scheduledTimer(withTimeInterval: delay,
                                                  repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.fireDueScheduledSends() }
        }
        // Tight: the user chose this send time (see `TimerTolerance`).
        scheduledSendTimer?.tolerance = TimerTolerance.forInterval(
            delay, cap: TimerTolerance.scheduledSendCap)
    }

    /// Send everything whose time has come.
    ///
    /// A row leaves the schedule only when Gmail has the message, or when it
    /// is handed back to a free compose card (`ScheduledSendPolicy`):
    /// - no network: the row stays ("Waiting for connection") and the sweep
    ///   stops — the rest would fail the same way;
    /// - dead sign-in, rate limit, server error: the row stays and the rest
    ///   of that account is skipped, so one account cannot starve another;
    /// - outright rejection: back into compose, unless the card is already
    ///   holding something (a second restore would replace the first and
    ///   lose it) — then the row stays until the card is free.
    ///
    /// Every attempt, including a retry after an ambiguous 5xx or timeout,
    /// first asks Gmail whether the stable Message-ID already arrived.
    func fireDueScheduledSends() async {
        guard !demoMode, !isShuttingDown, !scheduledSendFlushInFlight else { return }
        scheduledSendFlushInFlight = true
        defer { scheduledSendFlushInFlight = false }
        let due = scheduledSends.filter { $0.sendAt <= Date() }
        guard !due.isEmpty else { return }
        var holds = scheduledSendHolds
        var blockedAccounts: [String: ScheduledSendPolicy.Hold] = [:]
        sweep: for s in due {
            guard !isShuttingDown else { break }
            // `due` is a snapshot; Edit / Send Now / Discard during an
            // earlier row's network call may have taken this one away.
            guard let rowId = s.id,
                  scheduledSends.contains(where: { $0.id == rowId }) else { continue }
            let previous = holds[rowId]
            let now = Date()
            var p = pendingSend(from: s)
            let account = apiAccountId(for: p)
            // An account already known to need sign-in is not asked again:
            // each try would hit Google's token endpoint with a dead token.
            let blocked = accountsNeedingReauth.contains(account)
                ? ScheduledSendPolicy.Hold.signIn : blockedAccounts[account]
            if let blocked {
                holds[rowId] = .next(blocked, previous: previous, now: now)
                continue
            }
            scheduledSendInFlightRowId = rowId
            defer { scheduledSendInFlightRowId = nil }

            var action: ScheduledSendPolicy.Action?
            var failure: Error?
            switch await sentCheck(p) {
            case .found where ResendPolicy.isEdited(
                messageId: p.messageId, attemptedMessageId: p.attemptedMessageId):
                // The version from before the edit arrived. The edited text
                // goes back to the user, once the compose card is free.
                if composeRequest == nil, !isShuttingDown {
                    returnEditedSend(p)
                    _ = try? await db.write { db in try ScheduledSend.deleteOne(db, key: rowId) }
                    holds[rowId] = nil
                } else {
                    if previous?.hold != .rejected {
                        lastError = ResendPolicy.returnedEditedMessage
                    }
                    holds[rowId] = .next(.rejected, previous: previous, now: now)
                }
                continue
            case .found:
                // An earlier attempt reached Gmail after all. `send` threw
                // before its cleanup, so the draft it replaced is still
                // there and would read as an unsent message.
                _ = try? await db.write { db in try ScheduledSend.deleteOne(db, key: rowId) }
                holds[rowId] = nil
                if let draft = p.replacingDraft {
                    await deleteUnderlyingDraft(draft, silent: true)
                }
                continue
            case .notFound:
                break
            case .failed(let error):
                failure = error
                action = ScheduledSendPolicy.action(
                    afterSentCheckFailure: error, failingSince: previous?.since, now: now)
            }
            if action == nil {
                do {
                    try await db.write { db in try ScheduledSend.markAttempted(db, id: rowId) }
                    try await deliver(p)
                    _ = try? await db.write { db in try ScheduledSend.deleteOne(db, key: rowId) }
                    holds[rowId] = nil
                    Notifier.notify(title: "Scheduled message sent",
                                    body: s.subject.isEmpty ? s.toHeader : s.subject,
                                    id: "scheduled.\(rowId)")
                    continue
                } catch {
                    failure = error
                    p.attemptedMessageId = ResendPolicy.attemptedId(
                        afterFailure: error, messageId: p.messageId,
                        previous: p.attemptedMessageId)
                    action = ScheduledSendPolicy.action(
                        afterSendFailure: error, composeIsOpen: composeRequest != nil,
                        failingSince: previous?.since, now: now)
                }
            }
            switch action {
            case .stopSweep:
                isOffline = true
                break sweep
            case .hold(let hold):
                if hold == .signIn { requireReauthorization(for: account) }
                // Banner once per streak, not once per retry.
                if hold == .rejected, previous?.hold != .rejected, let failure {
                    lastError = "Scheduled send failed: \(failure.localizedDescription)"
                }
                if hold.blocksAccount { blockedAccounts[account] = hold }
                holds[rowId] = .next(hold, previous: previous, now: now)
            case .restoreToCompose:
                // Compose first, row second: a failed delete leaves a row
                // that is rejected again, never a message that is nowhere.
                if let failure { restoreFailedSend(p, error: failure) }
                _ = try? await db.write { db in try ScheduledSend.deleteOne(db, key: rowId) }
                holds[rowId] = nil
            case nil:
                break
            }
        }
        if holds != scheduledSendHolds { scheduledSendHolds = holds }
        reloadScheduledSends()
    }

    func send(from accountId: String, fromEmail: String = "",
              to: String, cc: String, bcc: String = "", subject: String,
              body: String, replyTo message: Message? = nil, forward: Bool = false,
              attachments: [MIMEBuilder.Attachment] = [],
              replacingDraft draft: Message? = nil,
              messageId: String? = nil) async throws {
        // For a forward, `message` is the forwarded original: it supplies the
        // HTML body below, but must not thread the send into its conversation.
        let threadParent = forward ? nil : message
        // Replies must send through the mailbox that owns the thread.
        // A mismatched From account used to pass a foreign threadId → Gmail 404.
        // Brand-new mail (even with an autosave draft on another mailbox)
        // honors `accountId` so a From change is not rewritten to the
        // original mailbox's default send-as.
        let apiAccountId = SendIdentityResolver.apiAccountId(
            requested: accountId,
            replyAccountId: threadParent?.accountId,
            draftAccountId: draft?.accountId)
        let identityEmail = fromEmail.isEmpty ? apiAccountId : fromEmail
        let bodyHTML = htmlAlternative(body: body,
                                       forwardOf: forward ? message : nil,
                                       replyTo: forward ? nil : message,
                                       draft: draft)
        let raw = MIMEBuilder.build(
            from: fromHeader(accountId: apiAccountId, fromEmail: identityEmail),
            to: to, cc: cc, bcc: bcc, subject: subject,
            bodyText: body, bodyHTML: bodyHTML,
            inReplyTo: threadParent?.messageIdHeader,
            references: threadParent?.referencesHeader ?? draft?.referencesHeader,
            messageId: messageId ?? MIMEBuilder.makeMessageID(),
            attachments: attachments
        )
        // A reply keeps its thread; so does a draft that lives in one — but
        // only when the local composite is owned by apiAccountId. Stale /
        // foreign threadIds used to 404 messages.send (compose shows
        // "Send failed: Gmail API error 404").
        let gmailThreadId = SendThreading.apiThreadId(
            localThreadId: SendThreading.localThreadId(
                replyThreadId: threadParent?.threadId,
                draftThreadId: draft?.threadId),
            apiAccountId: apiAccountId)
        let gmail = client(for: apiAccountId)
        do {
            try await gmail.send(raw: raw, threadId: gmailThreadId)
        } catch {
            // Thread gone on the server (deleted draft-only conversation,
            // pruned history, etc.): still deliver as a new conversation.
            guard gmailThreadId != nil, SendThreading.isNotFound(error) else { throw error }
            try await gmail.send(raw: raw, threadId: nil)
        }
        if let draft { await deleteUnderlyingDraft(draft, silent: true) }
        // Not awaited: a sync pass can queue behind a long one, and the
        // caller must drop its scheduled/outbox row the moment Gmail has
        // the message, or a quit in between would send it again.
        Task { await self.sync(accountId: apiAccountId) }
    }

    /// A send timeout (or 5xx) is ambiguous: Gmail may have accepted the
    /// message while the client saw a failure. Search by the stable RFC id
    /// before replaying a persisted send. A lookup that fails is reported
    /// as such — treating it as "not sent" is how a retry becomes a
    /// duplicate (`ScheduledSendPolicy.action(afterSentCheckFailure:)`).
    private func sentCheck(_ pending: PendingSend) async -> ResendPolicy.Lookup {
        guard let query = SendThreading.rfc822MessageIdQuery(ResendPolicy.lookupId(
            messageId: pending.messageId,
            attemptedMessageId: pending.attemptedMessageId)) else {
            return .notFound
        }
        do {
            // The mailbox `send` used, which for a reply is the thread's
            // owner and not necessarily `pending.accountId`.
            let page = try await client(for: apiAccountId(for: pending)).listMessages(
                query: query, maxResults: 1)
            return (page.messages ?? []).isEmpty ? .notFound : .found
        } catch {
            return .failed(error)
        }
    }

    /// HTML alternative for an outgoing message:
    /// 1. Untouched forward quote → original HTML under user text
    /// 2. Untouched reply quote → Gmail-style gmail_quote + original HTML
    /// 3. Unedited draft body → preserved draft HTML
    /// 4. Markdown body → rendered HTML (bold, headers, math, lists, …)
    /// 5. Otherwise → ComposeLinks linkification (markdown links + bare URLs)
    ///
    /// Forward single vs Forward-all is resolved by
    /// `ForwardComposer.matchHTMLUpgrade` (all-package first — see that
    /// method; drafts are excluded from Forward-all). Replies use
    /// `ReplyComposer` so nested history isn't re-markdown'd as `>` lines.
    private func htmlAlternative(body: String, forwardOf original: Message?,
                                 replyTo replyParent: Message? = nil,
                                 draft: Message?) -> String? {
        if let orig = original {
            let threadMsgs = messages(inThread: orig.threadId)
            if let match = ForwardComposer.matchHTMLUpgrade(
                body: body, original: orig, threadMessages: threadMsgs) {
                return ForwardComposer.htmlBody(userText: match.userText, parts: match.parts)
            }
            // Content drift (new mail in thread since compose) or an edited
            // quote: neither package matches → fall through to plain/markdown.
        }
        if let parent = replyParent,
           let match = ReplyComposer.matchHTMLUpgrade(body: body, original: parent) {
            return ReplyComposer.htmlBody(userText: match.userText, original: match.original)
        }
        if let draft, let html = draft.bodyHTML, !html.isEmpty, body == draft.bodyText {
            return html
        }
        // Markdown-authored body. Reply quotes that failed the upgrade above
        // still match `^>\s` here — best-effort, not Gmail-shaped.
        if Markdown.looksLikeMarkdown(body) {
            return Markdown.toHTML(body)
        }
        // Plain prose: still emit HTML when there are links to click.
        let fragment = ComposeLinks.htmlFragment(from: body)
        return fragment.isEmpty ? nil : fragment
    }

    /// Saves compose state as a real Gmail draft (shows up in Gmail too).
    /// Replaces `replacing` when re-saving an edited draft.
    /// - Parameter silent: skip the success toast (autosave / status UI owns feedback).
    /// - Parameter syncAfter: refresh local DB after save. Defaults to `!silent`
    ///   so autosave stays light; dismiss paths pass `true` so Drafts/thread
    ///   rows match Gmail (no stale "continue draft" after replace).
    /// - Returns: a lightweight Message stand-in for the new draft so the
    ///   next autosave can replace it without waiting on a full sync.
    @discardableResult
    func saveDraft(from accountId: String, fromEmail: String = "",
                   to: String, cc: String, bcc: String = "", subject: String,
                   body: String, replyTo message: Message? = nil, forward: Bool = false,
                   attachments: [MIMEBuilder.Attachment] = [],
                   replacing draft: Message? = nil,
                   silent: Bool = false,
                   syncAfter: Bool? = nil,
                   composingRequestId: UUID? = nil) async throws -> Message? {
        let shouldSync = syncAfter ?? !silent
        guard !demoMode else {
            if !silent { showNotice("Drafts aren't saved in the demo inbox") }
            return nil
        }
        // Same rules as send(): a forward's original doesn't thread the
        // draft, but supplies the HTML body when the quote is untouched.
        let threadParent = forward ? nil : message
        // Same mailbox rule as send(): replies stay put; new mail follows
        // the selected From even when replacing a draft on another mailbox.
        let apiAccountId = SendIdentityResolver.apiAccountId(
            requested: accountId,
            replyAccountId: threadParent?.accountId,
            draftAccountId: draft?.accountId)
        let identityEmail = fromEmail.isEmpty ? apiAccountId : fromEmail
        let raw = MIMEBuilder.build(
            from: fromHeader(accountId: apiAccountId, fromEmail: identityEmail),
            to: to, cc: cc, bcc: bcc, subject: subject, bodyText: body,
            bodyHTML: htmlAlternative(body: body,
                                      forwardOf: forward ? message : nil,
                                      replyTo: forward ? nil : message,
                                      draft: draft),
            inReplyTo: threadParent?.messageIdHeader,
            references: threadParent?.referencesHeader ?? draft?.referencesHeader,
            attachments: attachments
        )
        let gmailThreadId = SendThreading.apiThreadId(
            localThreadId: SendThreading.localThreadId(
                replyThreadId: threadParent?.threadId,
                draftThreadId: draft?.threadId),
            apiAccountId: apiAccountId)
        do {
            let gmail = client(for: apiAccountId)
            let created: GmailClient.GDraftRef
            // When createDraft 404s on a stale threadId we retry without it;
            // the stand-in must then use Gmail's *new* thread, not the dead one.
            var keptExistingThread = gmailThreadId != nil
            do {
                created = try await gmail.createDraft(raw: raw, threadId: gmailThreadId)
            } catch {
                // Same 404 fallback as send: stale draft thread → save as new.
                guard gmailThreadId != nil, SendThreading.isNotFound(error) else { throw error }
                created = try await gmail.createDraft(raw: raw, threadId: nil)
                keptExistingThread = false
            }
            let newLocalId = "\(apiAccountId):\(created.message.id)"
            // Claim the new id for the open editor before its row can appear
            // locally, so the orange draft card and the long-thread banner
            // never flash under the editor that owns this draft.
            if let composingRequestId {
                noteComposingDraft(newLocalId, requestId: composingRequestId)
            }
            // Write the real new draft locally and drop the old one in one
            // transaction. The Drafts row and the open conversation then stay
            // in place across autosaves (see `SyncEngine.replaceLocalDraft`).
            // One messages.get per save; a failure falls back to the old
            // delete-only path and the next sync fills the row in.
            let swapped = await adoptSavedDraft(gmailMessageId: created.message.id,
                                                accountId: apiAccountId, replacing: draft)
            if let draft {
                await deleteUnderlyingDraft(draft, silent: true,
                                            removeLocal: swapped == nil)
            }
            if !silent {
                showNotice("Draft saved — find it in Drafts")
            }
            if shouldSync {
                // Not awaited: a save must not wait behind a queued sync pass.
                Task { await self.sync(accountId: apiAccountId) }
            }
            if let swapped { return swapped }
            // Stand-in for replace chaining. Prefer the local account-prefixed
            // id we already know only when Gmail actually accepted that thread.
            let localThreadId: String
            if keptExistingThread,
               let known = threadParent?.threadId ?? draft?.threadId {
                localThreadId = known
            } else {
                localThreadId = "\(apiAccountId):\(created.message.threadId)"
            }
            return Message(
                id: "\(apiAccountId):\(created.message.id)",
                accountId: apiAccountId,
                gmailId: created.message.id,
                threadId: localThreadId,
                fromHeader: fromHeader(accountId: apiAccountId, fromEmail: identityEmail),
                toHeader: to, ccHeader: cc, bccHeader: bcc,
                subject: subject, date: Date(), snippet: String(body.prefix(120)),
                bodyText: body, bodyHTML: nil,
                messageIdHeader: "",
                // Carry the chain forward: the next replace builds References
                // from this when there is no reply parent to read it from.
                referencesHeader: threadParent?.referencesHeader
                    ?? draft?.referencesHeader ?? "",
                labelIds: "DRAFT", isUnread: false, hasAttachment: !attachments.isEmpty)
        } catch {
            // Always surface close-path failures (silent=false). Autosave keeps
            // lastError clean and uses the in-card "Draft not saved" status.
            // Connectivity failures never reach the banner: the caller keeps
            // the draft locally instead (see `persistDraft`).
            if !silent, OfflinePolicy.surfacesSyncFailure(error) {
                lastError = "Draft not saved: \(error.localizedDescription)"
            }
            throw error
        }
    }

    /// Fetch the draft Gmail just created and swap it in for `old` locally.
    /// Returns the stored message (full headers and body, for the next
    /// replace), or nil when the fetch or write failed — the caller then
    /// removes `old` the old way and relies on the next sync.
    private func adoptSavedDraft(gmailMessageId: String, accountId: String,
                                 replacing old: Message?) async -> Message? {
        do {
            let g = try await client(for: accountId).getMessage(id: gmailMessageId, format: "full")
            let (parsed, atts) = MessageParser.parse(g, accountId: accountId)
            guard ForwardComposer.isLiveDraft(parsed.labelIds) else { return nil }
            let touched = try await db.write { db in
                try SyncEngine.replaceLocalDraft(
                    db, replacing: old,
                    with: .init(message: parsed, attachments: atts, headersOnly: false))
            }
            applyThreadContentChange(.threads(touched))
            for threadId in touched {
                await threadDetailRepository.drop(threadId: threadId)
            }
            refreshListRows(forDraftThreads: touched)
            return parsed
        } catch {
            return nil
        }
    }

    /// Patch the loaded list after an autosave swap without a full reload,
    /// so selection and scroll stay put while the user types. A thread that
    /// is new to the Drafts list (first save of a new compose, or Gmail
    /// moved the draft) needs a reload to be inserted in order.
    private func refreshListRows(forDraftThreads ids: Set<String>) {
        let rows = (try? db.read { db in
            try MailThread.filter(ids.contains(Column("id"))).fetchAll(db)
        }) ?? []
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var updated = threads
        var missingFromDrafts = false
        for id in ids {
            let idx = updated.firstIndex(where: { $0.id == id })
            switch (idx, byId[id]) {
            case let (idx?, row?): updated[idx] = row
            case let (idx?, nil): updated.remove(at: idx)
            case (nil, let row?): if row.inDrafts { missingFromDrafts = true }
            case (nil, nil): break
            }
        }
        if updated != threads { threads = updated }
        if missingFromDrafts, selectedView == .drafts { reloadThreads() }
    }

    /// Where a compose draft ended up.
    enum DraftSaveOutcome {
        /// A real Gmail draft (the replace chain continues from it).
        case uploaded(Message)
        /// No network: kept in the Outbox; `flushLocalDrafts` uploads it.
        case keptLocally(LocalDraft)
        /// Gmail rejected it (lastError set on the close path).
        case failed
    }

    /// `saveDraft` with the offline fallback the composer needs: a draft that
    /// cannot reach Gmail is written to `localDraft` (updating `local` in
    /// place when this compose already owns an Outbox row) so closing the
    /// card on a plane never drops the text. A later save that *does* reach
    /// Gmail deletes the Outbox row.
    ///
    /// A draft with `missingAttachments` also stays local: a Gmail save
    /// would replace the only copy of those files.
    func persistDraft(from accountId: String, fromEmail: String = "",
                      to: String, cc: String, bcc: String = "", subject: String,
                      body: String, replyTo message: Message? = nil, forward: Bool = false,
                      forwardAll: Bool = false,
                      attachments: [MIMEBuilder.Attachment] = [],
                      missingAttachments: [MissingAttachment] = [],
                      replacing draft: Message? = nil,
                      local: LocalDraft? = nil,
                      silent: Bool = false,
                      syncAfter: Bool? = nil,
                      composingRequestId: UUID? = nil) async -> DraftSaveOutcome {
        // Set when Gmail was reachable but refused the save on the close path.
        var rejection: Error?
        if DraftSavePolicy.uploads(isOffline: isOffline, missing: missingAttachments) {
            do {
                guard let saved = try await saveDraft(
                    from: accountId, fromEmail: fromEmail, to: to, cc: cc, bcc: bcc,
                    subject: subject, body: body, replyTo: message, forward: forward,
                    attachments: attachments, replacing: draft, silent: silent,
                    syncAfter: syncAfter,
                    composingRequestId: composingRequestId) else { return .failed }
                if let local { deleteLocalDraft(local, silent: true) }
                isOffline = false
                return .uploaded(saved)
            } catch {
                guard DraftSavePolicy.keepsDraftLocally(error: error, closing: !silent)
                else { return .failed }
                if DraftSavePolicy.marksOffline(error) { isOffline = true }
                else { rejection = error }
            }
        }
        let now = Date()
        var row = local ?? LocalDraft(
            id: nil, accountId: accountId, fromEmail: fromEmail,
            toHeader: to, ccHeader: cc, bccHeader: bcc, subject: subject, body: body,
            replyToMessageId: message?.id, forward: forward, forwardAll: forwardAll,
            replacingDraftId: draft?.id,
            attachmentsJSON: ScheduledSend.encodeAttachments(attachments),
            createdAt: now, updatedAt: now)
        row.accountId = accountId
        row.fromEmail = fromEmail
        row.toHeader = to; row.ccHeader = cc; row.bccHeader = bcc
        row.subject = subject; row.body = body
        row.replyToMessageId = message?.id
        row.forward = forward; row.forwardAll = forwardAll
        row.replacingDraftId = draft?.id
        row.attachmentsJSON = ScheduledSend.encodeAttachments(attachments)
        row.missingAttachmentsJSON = MissingAttachment.encode(missingAttachments)
        row.updatedAt = now
        let stored: LocalDraft
        let pending = row
        do {
            stored = try await db.write { db -> LocalDraft in
                var saved = pending
                // Update in place only while the row is still there. The
                // reconnect flush (or a Discard) can retire it between two
                // autosaves; `update` would then throw and the composer would
                // report "Draft not saved" with the text nowhere on disk.
                var exists = false
                if let id = saved.id {
                    exists = try LocalDraft.filter(Column("id") == id).fetchCount(db) > 0
                }
                if exists {
                    try saved.update(db)
                } else {
                    // Read the rowid back explicitly: the composer keys every
                    // later autosave on it, and a nil id would stack copies.
                    saved.id = nil
                    try saved.insert(db)
                    saved.id = db.lastInsertedRowID
                }
                return saved
            }
        } catch {
            if !silent { lastError = "Draft not saved: \(error.localizedDescription)" }
            return .failed
        }
        reloadLocalDrafts()
        if let rejection {
            // `saveDraft` bannered "Draft not saved"; the text is in the Outbox now.
            lastError = DraftSavePolicy.keptAfterRejectionMessage(rejection)
        } else if !silent, !missingAttachments.isEmpty {
            lastError = MissingAttachment.keptMessage
        } else if !silent {
            showNotice(OfflinePolicy.localDraftNotice)
        }
        return .keptLocally(stored)
    }

    /// Download the files of every message source in `missing`. A source
    /// that is gone, or that lists no files although the message has some,
    /// stays missing — it must not read as "this draft has no files".
    func loadMissingAttachments(_ missing: [MissingAttachment]) async -> MissingAttachment.Load {
        var load = MissingAttachment.Load()
        for source in missing {
            guard let id = source.messageId else { continue }
            let message = messageBody(id: id)
            do {
                guard let message else { throw CocoaError(.fileNoSuchFile) }
                let files = try await loadAttachments(for: message)
                guard !files.isEmpty else { throw CocoaError(.fileNoSuchFile) }
                load.loaded.append((source, files))
            } catch {
                if OfflinePolicy.shouldDefer(error) { isOffline = true }
                load.error = error
                load.errorAccountId = message?.accountId
            }
        }
        return load
    }

    // MARK: - Outbox (drafts saved offline)

    func reloadLocalDrafts() {
        localDrafts = (try? db.read {
            try LocalDraft.order(Column("updatedAt").desc).fetchAll($0)
        }) ?? []
    }

    /// Reopen an Outbox draft in compose. The row stays until the editor
    /// uploads or discards it; autosave keeps updating it while offline.
    func editLocalDraft(_ local: LocalDraft) {
        let replyTo = local.replyToMessageId.flatMap { messageBody(id: $0) }
        let draft = local.replacingDraftId.flatMap { messageBody(id: $0) }
        let restore = PendingSend(accountId: local.accountId, fromEmail: local.effectiveFromEmail,
                                  to: local.toHeader, cc: local.ccHeader,
                                  bcc: local.bccHeader, subject: local.subject, body: local.body,
                                  replyTo: replyTo, forward: local.forward,
                                  forwardAll: local.forwardAll,
                                  attachments: local.attachments, replacingDraft: draft)
        var request = ComposeRequest(replyTo: replyTo, forward: local.forward,
                                     forwardAll: local.forwardAll,
                                     editDraft: draft, restore: restore)
        request.localDraft = local
        openCompose(request)
    }

    func deleteLocalDraft(_ local: LocalDraft, silent: Bool = false) {
        guard let id = local.id else { return }
        try? db.write { db in _ = try LocalDraft.deleteOne(db, key: id) }
        if composingLocalDraftId == id { composingLocalDraftId = nil }
        reloadLocalDrafts()
        if !silent { showNotice("Offline draft discarded") }
    }

    /// Upload Outbox drafts as real Gmail drafts, oldest first, skipping the
    /// one open in compose (its editor owns it). Stops at the first
    /// connectivity failure; an account that needs sign-in is skipped, so it
    /// cannot block the others. A draft whose files still do not load stays
    /// in the Outbox, and the Gmail draft it replaces stays too. One
    /// Drafts-mailbox sync afterwards so the uploaded rows appear where the
    /// user expects them.
    func flushLocalDrafts() async {
        guard !demoMode, !isShuttingDown, !localDraftFlushInFlight else { return }
        localDraftFlushInFlight = true
        defer { localDraftFlushInFlight = false }
        let rows = (try? await db.read {
            try LocalDraft.order(Column("createdAt")).fetchAll($0)
        }) ?? []
        guard !rows.isEmpty else {
            if !localDrafts.isEmpty { reloadLocalDrafts() }
            return
        }
        var uploadedAccounts: Set<String> = []
        var uploadedCount = 0
        flush: for local in rows where local.id != composingLocalDraftId {
            guard !isShuttingDown else { break }
            let replyTo = local.replyToMessageId.flatMap { messageBody(id: $0) }
            let draft = local.replacingDraftId.flatMap { messageBody(id: $0) }
            // The mailbox `saveDraft` uses, so a dead sign-in is reported
            // for the right account.
            let account = SendIdentityResolver.apiAccountId(
                requested: local.accountId,
                replyAccountId: local.forward ? nil : replyTo?.accountId,
                draftAccountId: draft?.accountId)
            guard !accountsNeedingReauth.contains(account) else { continue }
            var files = local.attachments
            do {
                let missing = local.missingAttachments
                if !missing.isEmpty {
                    // A file the user must supply again: nothing to retry.
                    guard missing.allSatisfy({ $0.messageId != nil }) else { continue }
                    let load = await loadMissingAttachments(missing)
                    if let error = load.error {
                        switch LocalDraftFlush.disposition(after: error) {
                        case .stopPass:
                            break flush
                        case .skipAccount:
                            requireReauthorization(for: load.errorAccountId ?? account)
                        case .keepRow:
                            break // The Outbox row says that files are missing.
                        }
                        continue
                    }
                    // Compose can open or discard the row during a download.
                    let current = try await db.read { db in
                        try LocalDraft.filter(Column("id") == local.id).fetchOne(db)
                    }
                    guard current == local, local.id != composingLocalDraftId else { continue }
                    files = MissingAttachment.applying(load, missing: missing, files: files).files
                }
                guard try await saveDraft(
                    from: local.accountId, fromEmail: local.fromEmail, to: local.toHeader,
                    cc: local.ccHeader, bcc: local.bccHeader, subject: local.subject,
                    body: local.body, replyTo: replyTo, forward: local.forward,
                    attachments: files, replacing: draft, silent: true,
                    syncAfter: false) != nil else { continue }
                isOffline = false
                uploadedAccounts.insert(local.accountId)
                uploadedCount += 1
                deleteLocalDraft(local, silent: true)
            } catch {
                switch LocalDraftFlush.disposition(after: error) {
                case .stopPass:
                    isOffline = true
                    break flush
                case .skipAccount:
                    // Its later rows are skipped above (accountsNeedingReauth).
                    requireReauthorization(for: account)
                case .keepRow:
                    lastError = "Couldn't upload an offline draft: \(error.localizedDescription)"
                }
            }
        }
        for account in uploadedAccounts {
            await syncDraftMailbox(account)
        }
        if uploadedCount > 0 {
            showNotice(uploadedCount == 1 ? "Offline draft uploaded to Drafts"
                                          : "\(uploadedCount) offline drafts uploaded to Drafts")
        }
    }

    /// Lightweight sync after a silent autosave session ends (✕ / Esc / replace).
    func syncDraftMailbox(_ accountId: String) async {
        guard !demoMode, !accountId.isEmpty else { return }
        await sync(accountId: accountId)
    }

    // MARK: - Draft management

    /// Newest non-draft in a thread — thin wrapper over
    /// `ForwardComposer.newestSentMessage` for callers that already hold the store.
    func newestSentMessage(inThread threadId: String) -> Message? {
        ForwardComposer.newestSentMessage(in: messages(inThread: threadId))
    }

    /// Newest draft in a thread.
    func newestDraft(inThread threadId: String) -> Message? {
        ForwardComposer.newestDraft(in: messages(inThread: threadId))
    }

    /// A thread that is nothing but an unsent draft — opening it should hop
    /// straight into compose (Notion Mail-style), not the reading pane.
    /// Draft replies inside real conversations still open the thread.
    /// Discarded `DRAFT TRASH` rows alone are trash, not a live draft-only hop.
    func isDraftOnly(_ thread: MailThread) -> Bool {
        // `inDrafts` ignores discarded DRAFT+TRASH in the historical union.
        guard thread.inDrafts else { return false }
        let suppressed = suppressedDraftMessageIds
        return (try? db.read { db in
            try DraftThreadQuery.isDraftOnly(
                db: db, threadId: thread.id, suppressing: suppressed)
        }) ?? false
    }

    /// Opens a specific draft back into compose. Reply drafts recover the
    /// parent message so send still attaches In-Reply-To and the Gmail-style
    /// HTML upgrade; forward / brand-new-compose drafts leave replyTo nil.
    func editDraft(_ draft: Message) {
        guard ForwardComposer.isLiveDraft(draft.labelIds) else { return }
        let msgs = messages(inThread: draft.threadId)
        // Prefer the in-memory full body when the card was header-only.
        let full = messageBody(id: draft.id) ?? draft
        let parent = Self.replyParent(forDraft: full, inThread: msgs)
        openCompose(ComposeRequest(replyTo: parent, editDraft: full))
    }

    /// Draft ids currently open in a compose editor. The in-thread draft card
    /// and the slim draft banner hide these so Continue doesn't leave a
    /// duplicate of the editor's own content in the conversation.
    var composingDraftMessageIds: Set<String> {
        composingDraftIdsByRequest.values.reduce(into: Set<String>()) {
            $0.formUnion($1)
        }
    }

    /// Compose claims the draft it is editing (and each autosave replacement).
    /// Late autosaves from a card that was already replaced/closed are ignored
    /// so a dead requestId cannot permanently re-hide the draft card.
    func noteComposingDraft(_ id: String?, requestId: UUID) {
        guard let id else { return }
        guard ComposingDraftVisibility.acceptsComposingNote(
            requestId: requestId,
            activeComposeRequestId: composeRequest?.id) else { return }
        composingDraftIdsByRequest[requestId, default: []].insert(id)
    }

    /// Compose card unmounted — its draft card may show again.
    func endComposingDrafts(requestId: UUID) {
        composingDraftIdsByRequest.removeValue(forKey: requestId)
    }

    /// Opens the newest draft in a thread (list/context-menu / top-banner entry).
    /// Prefer a live draft that is not already open in compose so the
    /// long-thread banner (shown when a sibling is unsent) doesn't re-open
    /// the draft you're already editing.
    func editDraft(inThread thread: MailThread) {
        let msgs = messages(inThread: thread.id)
        let composing = composingDraftMessageIds
        let candidate = msgs
            .filter { ForwardComposer.isLiveDraft($0.labelIds) }
            .filter { !composing.contains($0.id) }
            .max(by: { $0.date < $1.date })
            ?? newestDraft(inThread: thread.id)
        guard let draft = candidate else { return }
        // The draft is already open (its Drafts row now stays put while
        // compose autosaves). Reopening would remount the editor on an id
        // the outgoing card is about to replace — two drafts. Show the
        // open card instead.
        if ComposingDraftVisibility.reusesOpenCompose(
            draftId: draft.id, composingDraftIds: composing,
            hasOpenCompose: composeRequest != nil) {
            if composeMinimized { composeMode = .expanded }
            return
        }
        editDraft(draft)
    }

    /// Latest non-draft message to thread a reopened reply draft against.
    /// Nil for forward drafts (body carries the forward marker / Fwd: subject)
    /// and for draft-only threads (new compose never left the box).
    static func replyParent(forDraft draft: Message, inThread msgs: [Message]) -> Message? {
        ComposeDrafts.replyParent(forDraft: draft, inThread: msgs)
    }

    /// Deletes the Gmail draft behind a local draft message.
    ///
    /// Local row is removed first so Discard cannot leave a stuck card when
    /// `drafts.list` has no match (orphaned local, already-trashed DRAFT, race
    /// after replace). Remote delete is best-effort after that.
    /// `removeLocal: false` when the caller already dropped the row (the
    /// autosave swap); only the remote delete runs then.
    func deleteUnderlyingDraft(_ draftMessage: Message, silent: Bool = false,
                               removeLocal: Bool = true) async {
        if removeLocal {
            removeLocalDraftMessage(draftMessage, refreshList: !silent)
        }

        guard !demoMode else {
            if !silent { showNotice("Draft deleted") }
            return
        }

        do {
            let client = client(for: draftMessage.accountId)
            let drafts = try await client.listDrafts()
            let refs = drafts.map { (id: $0.id, messageId: $0.message.id) }
            if let draftId = ForwardComposer.remoteDraftId(
                forGmailMessageId: draftMessage.gmailId, drafts: refs) {
                try await client.deleteDraft(id: draftId)
            }
            // No list match: already gone on the server — local row is enough.
            if !silent {
                showNotice("Draft deleted")
                await sync(accountId: draftMessage.accountId)
            }
        } catch {
            // Local is already gone for this session. A failed remote delete
            // can still resurrect the row on the next successful sync; the
            // non-silent path surfaces lastError so the user knows.
            if !silent { lastError = error.localizedDescription }
        }
    }

    /// Drop a draft message row and re-derive (or delete) its thread so the
    /// open reading pane and denorm flags update without waiting on history.
    /// Extracted static core is unit-tested against an in-memory DB.
    private func removeLocalDraftMessage(_ draftMessage: Message, refreshList: Bool) {
        let threadId = draftMessage.threadId
        let accountId = draftMessage.accountId
        let outcome = (try? db.write { db in
            try SyncEngine.deleteLocalMessage(
                db, messageId: draftMessage.id, threadId: threadId, accountId: accountId)
        }) ?? .missing
        guard outcome != .missing else { return }
        applyThreadContentChange(.threads([threadId]))
        Task { await threadDetailRepository.drop(threadId: threadId) }
        if refreshList {
            reloadThreads()
        } else if outcome == .threadDeleted {
            // Silent paths (send / replace) leave selection alone so the
            // follow-up sync can re-seat the thread without yanking to row 0.
            threads.removeAll { $0.id == threadId }
        } else if let updated = try? db.read({ try MailThread.fetchOne($0, key: threadId) }),
                  let idx = threads.firstIndex(where: { $0.id == threadId }) {
            threads[idx] = updated
        }
    }

    /// Discard a specific draft (card-level Discard / confirmed alert).
    func deleteDraft(_ draft: Message) {
        Task { await deleteUnderlyingDraft(draft) }
    }

    /// Discard the newest draft in a thread (list context menu).
    func deleteDraft(inThread thread: MailThread) {
        guard let draft = newestDraft(inThread: thread.id) else { return }
        deleteDraft(draft)
    }

    /// Download every attachment on a message into a folder the user picks.
    func saveAllAttachments(_ attachments: [AttachmentRow], message: Message) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save \(attachments.count) Attachments Here"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        Task {
            do {
                for att in attachments {
                    let data = try await downloadAttachment(att, message: message)
                    let dest = Self.availableAttachmentURL(
                        in: dir, filename: MessageParser.safeFilename(att.filename))
                    try data.write(to: dest, options: .atomic)
                    Self.markQuarantined(dest)
                }
                await MainActor.run {
                    showNotice("Saved \(attachments.count) attachments")
                    NSWorkspace.shared.activateFileViewerSelecting([dir])
                }
            } catch {
                await MainActor.run { self.lastError = error.localizedDescription }
            }
        }
    }
}
