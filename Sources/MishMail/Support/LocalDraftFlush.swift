import Foundation

/// What an Outbox upload failure means for the rest of the pass. Pure;
/// `MailStore.flushLocalDrafts` owns the loop. Same split as
/// `ThreadOpReplay`: a dead sign-in belongs to one account only.
enum LocalDraftFlush {
    enum Disposition: Equatable {
        /// No network: no account can upload.
        case stopPass
        /// This account needs sign-in; the other accounts' drafts still go.
        case skipAccount
        /// The row stays and is tried again next pass.
        case keepRow
    }

    static func disposition(after error: Error) -> Disposition {
        if OfflinePolicy.shouldDefer(error) { return .stopPass }
        if AccountLifecycle.isReauthRequired(error) { return .skipAccount }
        return .keepRow
    }
}
