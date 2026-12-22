import Foundation

/// Inbox auto-sort / classify policy. `MailStore` still owns the in-memory
/// category map (it is observable UI state); this type decides whether a
/// silent pass may run and how long a failure backs off.
enum AITriage {
    static let autoClassifyKey = "autoClassifyEnabled"
    /// Compose generates reply chips as soon as a reply opens (default off: the
    /// "Suggest replies" button starts them). Not the older
    /// "composeSuggestReplies" key, whose default was on.
    static let autoSuggestRepliesKey = "composeAutoSuggestReplies"
    /// Quiet auto-sort backs off this long after a failure so a down server
    /// isn't retried on every poll tick.
    static let failurePause: TimeInterval = 600

    /// Missing key means on — the historical default.
    static func isAutoClassifyEnabled(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: autoClassifyKey) == nil
            || defaults.bool(forKey: autoClassifyKey)
    }

    /// Silent auto-sort must not upload inbox snippets to a cloud host.
    /// `nil` config means no provider resolved — do not skip; the classify
    /// pass runs and fails locally, same as before.
    static func shouldSkipSilentAutoSort(config: LLMProviderConfig?, model: String? = nil) -> Bool {
        guard let config else { return false }
        return LLMRemotePolicy.blocksSilentAutoSort(config)
            || (config.kind == .ollama
                && LLMRemotePolicy.isOllamaCloudModel(model ?? config.defaultModel))
    }

    static func isFailurePauseActive(pausedUntil: Date?, now: Date = Date()) -> Bool {
        guard let pause = pausedUntil else { return false }
        return pause > now
    }
}
