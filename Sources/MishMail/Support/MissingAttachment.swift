import Foundation

/// A file set that belongs to a draft but is not in the compose card.
///
/// Saving a draft replaces the Gmail draft it came from, so a save that does
/// not know about these would delete the only copy of the files. While any
/// entry is left, the draft stays in the Outbox (`LocalDraft`) and the old
/// Gmail draft is not touched. The user can drop an entry on purpose.
enum MissingAttachment: Codable, Hashable {
    /// Files of this `Message.id` (the reopened draft, or a forwarded
    /// original) that did not download. A later save tries again.
    case message(String)
    /// A picked file that could not be read. Only the user can supply it.
    case file(String)

    var messageId: String? {
        if case .message(let id) = self { return id }
        return nil
    }

    /// Result of one download pass. A source loads completely or not at all.
    struct Load {
        var loaded: [(source: MissingAttachment, files: [MIMEBuilder.Attachment])] = []
        var error: Error?
        /// Mailbox that `error` came from.
        var errorAccountId: String?
    }

    /// Fold a download pass into the card. Sources that are no longer listed
    /// (already folded in, or dropped by the user) are ignored, so applying
    /// the same pass twice adds nothing.
    static func applying(_ load: Load, missing: [MissingAttachment],
                         files: [MIMEBuilder.Attachment])
        -> (missing: [MissingAttachment], files: [MIMEBuilder.Attachment]) {
        var missing = missing
        var files = files
        for item in load.loaded where missing.contains(item.source) {
            missing.removeAll { $0 == item.source }
            files.append(contentsOf: item.files)
        }
        return (missing, files)
    }

    // MARK: Storage (`LocalDraft.missingAttachmentsJSON`)

    static func encode(_ missing: [MissingAttachment]) -> Data {
        (try? JSONEncoder().encode(missing)) ?? Data("[]".utf8)
    }

    /// Unreadable data means "something is missing", never "nothing is":
    /// the wrong guess the other way deletes files.
    static func decode(_ data: Data) -> [MissingAttachment] {
        (try? JSONDecoder().decode([MissingAttachment].self, from: data))
            ?? [.file("Attachment")]
    }

    // MARK: Text

    static func chipLabel(_ missing: [MissingAttachment]) -> String {
        let names = missing.compactMap { item -> String? in
            if case .file(let name) = item { return name }
            return nil
        }
        if names.count == missing.count, let first = names.first {
            return names.count == 1 ? "\(first) not loaded" : "\(names.count) files not loaded"
        }
        return "Attachments not loaded"
    }

    static let sendBlockedMessage =
        "Some attachments aren't loaded. Retry or remove them, then send."

    static func unreadableMessage(_ names: [String]) -> String {
        "Couldn't read \(names.joined(separator: ", ")). Attach it again or remove it."
    }

    /// Banner when a closed draft is kept because files are missing.
    static let keptMessage = "Some attachments couldn't be loaded. Your changes are in the "
        + "Outbox, and the original message is unchanged."
}
