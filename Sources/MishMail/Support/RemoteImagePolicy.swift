import Foundation

/// How remote images in HTML mail are allowed without a per-message click.
///
/// Default stays `.ask` (privacy-first: tracking pixels blocked until opt-in).
/// `.vip` is the middle ground — trusted senders get images automatically;
/// everyone else still needs Load images. `.always` is the full open policy.
enum RemoteImagePolicy: String, CaseIterable, Identifiable {
    case ask
    case vip
    case always

    var id: String { rawValue }

    static let defaultsKey = "remoteImagePolicy"
    /// Brief boolean toggle shipped before the three-way picker.
    static let legacyBoolKey = "loadRemoteImagesByDefault"

    var title: String {
        switch self {
        case .ask: return "Ask each time"
        case .vip: return "VIP senders"
        case .always: return "Always"
        }
    }

    /// Policy-specific explanation. Settings appends the shared cleartext note.
    var footer: String {
        switch self {
        case .ask:
            return "Each message shows Load images (and the thread can load all at once). Remote images can track opens."
        case .vip:
            return "HTTPS images load automatically only from VIP senders that pass Gmail's authentication checks. Other messages still need a click."
        case .always:
            return "HTTPS images load in every message."
        }
    }

    /// Whether this message may fetch remote images without a further click.
    /// `messageOptIn` / `threadOptIn` are explicit UI loads for this session.
    ///
    /// `senderAuthenticated` is the verdict parsed from Gmail's own
    /// `Authentication-Results` header at ingest: the `From:` header itself
    /// is unauthenticated, so under `.vip` anything but an aligned DMARC pass
    /// blocks auto-load (a spoofed VIP address must not fire tracking pixels).
    /// `nil` (rows synced before the verdict was stored — i.e. every existing
    /// mailbox) also blocks: failing closed costs one explicit click per
    /// message, and both per-message and per-thread opt-ins always win.
    static func allows(
        policy: RemoteImagePolicy,
        senderEmail: String,
        vipEmails: Set<String>,
        messageOptIn: Bool,
        threadOptIn: Bool,
        senderAuthenticated: Bool? = nil,
        inSpam: Bool = false
    ) -> Bool {
        if messageOptIn || threadOptIn { return true }
        // Never by policy for spam, as in Gmail: a load tells the spammer
        // that the address is read.
        if inSpam { return false }
        switch policy {
        case .ask: return false
        case .always: return true
        case .vip:
            guard senderAuthenticated == true else { return false }
            let email = senderEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !email.isEmpty && vipEmails.contains(email)
        }
    }

    /// One-shot migration from the old boolean default onto the string key.
    ///
    /// Only writes when the legacy key was actually present — fresh installs
    /// leave `remoteImagePolicy` unset so a future default change still applies.
    /// MessageCard reads the key via `@AppStorage` with an `.ask` fallback;
    /// the main window runs this in `onAppear` before threads are usually open,
    /// so a legacy-always user only theoretically sees a brief ask window.
    static func migrateIfNeeded(_ defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: defaultsKey) == nil else { return }
        guard defaults.object(forKey: legacyBoolKey) != nil else { return }
        if defaults.bool(forKey: legacyBoolKey) {
            defaults.set(RemoteImagePolicy.always.rawValue, forKey: defaultsKey)
        } else {
            defaults.set(RemoteImagePolicy.ask.rawValue, forKey: defaultsKey)
        }
        defaults.removeObject(forKey: legacyBoolKey)
    }

    static func stored(_ defaults: UserDefaults = .standard) -> RemoteImagePolicy {
        migrateIfNeeded(defaults)
        let raw = defaults.string(forKey: defaultsKey) ?? RemoteImagePolicy.ask.rawValue
        return RemoteImagePolicy(rawValue: raw) ?? .ask
    }

    static func allows(_ message: Message, policy: RemoteImagePolicy,
                       vipEmails: Set<String>, messageOptIn: Bool = false,
                       threadOptIn: Bool = false) -> Bool {
        allows(policy: policy,
               senderEmail: MessageParser.emailAddress(message.fromHeader),
               vipEmails: vipEmails,
               messageOptIn: messageOptIn,
               threadOptIn: threadOptIn,
               senderAuthenticated: message.senderAuth,
               inSpam: message.labelIds.split(separator: " ").contains("SPAM"))
    }
}
