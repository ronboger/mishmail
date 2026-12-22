import Foundation

/// Keeps a manual resend (Send Now, or Edit then Send) from delivering a
/// message twice. Pure; `MailStore` owns the Gmail lookup.
///
/// `attemptedMessageId` is the Message-ID of an earlier attempt whose outcome
/// is unknown. Empty means no attempt can have reached Gmail, so no lookup is
/// needed. When it differs from the current Message-ID, the user edited the
/// message after that attempt.
enum ResendPolicy {
    /// The parts of a message the user can change in compose.
    struct Content: Equatable {
        var from: String
        var to: String
        var cc: String
        var bcc: String
        var subject: String
        var body: String
        var attachments: [MIMEBuilder.Attachment]
    }

    enum Lookup {
        case found
        case notFound
        /// The lookup failed; whether Gmail has the message is unknown.
        case failed(Error)
    }

    enum Action: Equatable {
        /// Safe to send.
        case deliver
        /// Gmail has this exact message. Finish as if the send succeeded.
        case alreadySent
        /// Gmail has the version from before the edit. Sending would put two
        /// versions in the recipient's inbox; dropping would lose the edit.
        /// Only the user can choose.
        case returnEdited
        /// Unknown: wait in the schedule, where each retry checks again.
        case wait(ScheduledSendPolicy.Action)
    }

    static func action(after lookup: Lookup, messageId: String,
                       attemptedMessageId: String) -> Action {
        switch lookup {
        case .notFound:
            return .deliver
        case .found:
            return isEdited(messageId: messageId, attemptedMessageId: attemptedMessageId)
                ? .returnEdited : .alreadySent
        case .failed(let error):
            // Same rules as the due-sweep: nil means Gmail will never answer.
            guard let hold = ScheduledSendPolicy.action(
                afterSentCheckFailure: error, failingSince: nil) else { return .deliver }
            return .wait(hold)
        }
    }

    static func isEdited(messageId: String, attemptedMessageId: String) -> Bool {
        !attemptedMessageId.isEmpty && attemptedMessageId != messageId
    }

    /// The Message-ID to look up before a send.
    static func lookupId(messageId: String, attemptedMessageId: String) -> String {
        attemptedMessageId.isEmpty ? messageId : attemptedMessageId
    }

    /// `attemptedMessageId` once a send threw. A clear refusal (4xx, dead
    /// sign-in) proves this attempt did not arrive, so it adds nothing.
    static func attemptedId(afterFailure error: Error, messageId: String,
                            previous: String) -> String {
        switch RemoteFailureKind.classify(error) {
        case .offline, .retryable: return messageId
        case .reauth, .permanent: return previous
        }
    }

    /// Message-ID for a message that went back through compose. Unchanged
    /// content is the same message; edited content is a new one, so a lookup
    /// can tell which version arrived.
    static func messageId(restored: String, freshId: String,
                          contentChanged: Bool) -> String {
        contentChanged ? freshId : restored
    }

    static let alreadySentNotice = "Already sent — Gmail has this message from an earlier try"
    static let returnedEditedMessage = "Your edits were not sent. Gmail already sent the version "
        + "from before your edits. Send again to send this version too."
    static let waitingNotice =
        "Not sent yet — checking with Gmail for an earlier copy. The message is in Scheduled"
}
