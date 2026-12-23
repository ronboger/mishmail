import Foundation

/// The document a message card asks WebKit for when it first opens. The card
/// and the preparation must agree on it, or a prepared view is never claimed.
struct HTMLBodyRequest {
    let key: HTMLBodyLoadKey
    let html: String
    let preassembled: String?

    /// Nil when there is nothing to prepare: no HTML, a plain-text head, a
    /// body that waits for a click, or remote images (they arrive after the
    /// first paint, so the height is not final anyway).
    static func opening(_ message: Message, prep: MessageHTMLPrep?,
                        inlinedHTML: String? = nil, inlinedPrep: MessageHTMLPrep? = nil,
                        allowRemoteImages: Bool, fontScale: Double) -> HTMLBodyRequest? {
        let inlined = inlinedHTML?.isEmpty == false
        guard !allowRemoteImages,
              let html = inlined ? inlinedHTML : message.bodyHTML, !html.isEmpty,
              let prep = inlined ? inlinedPrep : prep,
              inlined || prep.textHead == nil else { return nil }
        let authored = prep.htmlHead != nil
        guard !HTMLBodyRenderPolicy.requiresExplicitLoad(
            byteCount: authored ? prep.htmlHeadBytes : prep.htmlBytes,
            userApproved: false) else { return nil }
        let documents = prep.documents.flatMap {
            abs($0.fontScale - fontScale) < 0.001 ? $0 : nil
        }
        return HTMLBodyRequest(
            key: HTMLBodyLoadKey(
                contentID: contentID(messageId: message.id, authored: authored, inlined: inlined),
                allowRemoteImages: allowRemoteImages, fontScale: fontScale),
            html: prep.htmlHead ?? html,
            preassembled: documents?.readyDocument(
                authored: authored, allowRemoteImages: allowRemoteImages))
    }

    static func contentID(messageId: String, authored: Bool, inlined: Bool) -> String {
        messageId + (authored ? ":authored" : ":full") + (inlined ? ":cid" : "")
    }
}

@MainActor
enum HTMLBodyPreparationLimit {
    /// A slow body opens in steps rather than leave a click without effect.
    static let nanoseconds: UInt64 = 400_000_000

    /// Run `work`, but cancel it and return after `limit` at the latest.
    static func run(_ limit: UInt64 = nanoseconds,
                    _ work: @escaping @MainActor () async -> Void) async {
        let task = Task { @MainActor in await work() }
        let timer = Task { try? await Task.sleep(nanoseconds: limit) }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var waiting: CheckedContinuation<Void, Never>? = continuation
                let finish = { @MainActor in
                    waiting?.resume()
                    waiting = nil
                }
                Task { @MainActor in await task.value; finish() }
                Task { @MainActor in await timer.value; finish() }
            }
        } onCancel: {
            task.cancel()
            timer.cancel()
        }
        timer.cancel()
        task.cancel()
    }
}
