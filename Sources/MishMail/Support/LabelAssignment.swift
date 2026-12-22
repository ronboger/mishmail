import Foundation

/// The label picker's rules for one thread or a checked set.
///
/// Gmail labels belong to one account, and their ids repeat across accounts.
/// A row in the picker is therefore a label *name*; every thread gets the id
/// its own account has for that name, and a thread whose account has no such
/// label is skipped.
enum LabelAssignment {
    enum State: Equatable { case none, some, all }

    struct Choice: Identifiable, Equatable {
        /// Spelled as in the first account that has it.
        let name: String
        /// The account `name` and the row's color come from.
        let accountId: String
        /// Account → its Gmail id for this name.
        let labelIds: [String: String]
        /// Among the threads that can take the label.
        let state: State
        /// Threads whose account has the label.
        let eligible: Int

        var id: String { name.lowercased() }
    }

    struct Group: Equatable {
        let accountId: String
        let labelId: String
        let threads: [MailThread]
    }

    struct Plan: Equatable {
        /// False removes the label.
        let applies: Bool
        /// Only threads the action changes, so its undo gives back exactly
        /// the mixed state it started from.
        let groups: [Group]
        let skipped: [MailThread]
    }

    /// Every label the threads' accounts have, one row per name. Accounts in
    /// thread order, each account's labels in the user's order.
    static func choices(for threads: [MailThread],
                        labelsByAccount: [String: [LabelRow]]) -> [Choice] {
        let accountIds = accounts(of: threads)
        var order: [LabelRow] = []
        var idsByName: [String: [String: String]] = [:]
        for accountId in accountIds {
            for row in labelsByAccount[accountId] ?? [] {
                let key = row.name.lowercased()
                if idsByName[key] == nil { order.append(row) }
                idsByName[key, default: [:]][accountId] = row.gmailLabelId
            }
        }
        let applied = threads.map { (accountId: $0.accountId, labels: Set($0.labels)) }
        return order.map { row in
            let ids = idsByName[row.name.lowercased()] ?? [:]
            var eligible = 0, having = 0
            for thread in applied {
                guard let id = ids[thread.accountId] else { continue }
                eligible += 1
                if thread.labels.contains(id) { having += 1 }
            }
            return Choice(name: row.name, accountId: row.accountId, labelIds: ids,
                          state: having == 0 ? .none : having == eligible ? .all : .some,
                          eligible: eligible)
        }
    }

    /// Some or none have the label → apply it to the rest. All have it →
    /// remove it.
    static func plan(labelIds: [String: String], threads: [MailThread]) -> Plan {
        let eligible = threads.filter { labelIds[$0.accountId] != nil }
        func has(_ t: MailThread) -> Bool {
            labelIds[t.accountId].map(t.labels.contains) ?? false
        }
        let applies = eligible.contains { !has($0) }
        let changing = eligible.filter { has($0) != applies }
        let groups = accounts(of: changing).compactMap { accountId -> Group? in
            guard let labelId = labelIds[accountId] else { return nil }
            return Group(accountId: accountId, labelId: labelId,
                         threads: changing.filter { $0.accountId == accountId })
        }
        return Plan(applies: applies, groups: groups,
                    skipped: threads.filter { labelIds[$0.accountId] == nil })
    }

    /// The accounts of `threads`, first seen first.
    static func accounts(of threads: [MailThread]) -> [String] {
        var seen = Set<String>()
        return threads.map(\.accountId).filter { seen.insert($0).inserted }
    }

    /// The name on the "Create …" row: the typed text, unless one of the
    /// threads' accounts already has that label.
    static func createName(query: String, threads: [MailThread],
                           labelsByAccount: [String: [LabelRow]]) -> String? {
        let name = query.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !threads.isEmpty else { return nil }
        let exists = accounts(of: threads).contains { accountId in
            (labelsByAccount[accountId] ?? []).contains {
                $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
        }
        return exists ? nil : name
    }

    // MARK: - Toasts

    static func undoLabel(_ plan: Plan, name: String) -> String {
        let n = plan.groups.reduce(0) { $0 + $1.threads.count }
        let noun = n == 1 ? "1 conversation" : "\(n) conversations"
        return plan.applies ? "Labeled \(noun) “\(name)”" : "Removed “\(name)” from \(noun)"
    }

    /// Nil when no thread missed out. A removal misses nobody: the skipped
    /// threads cannot have the label.
    static func skippedNotice(_ plan: Plan, name: String) -> String? {
        guard plan.applies, !plan.skipped.isEmpty else { return nil }
        let n = plan.skipped.count
        let noun = n == 1 ? "1 conversation" : "\(n) conversations"
        return "Skipped \(noun): no “\(name)” label in "
            + accounts(of: plan.skipped).joined(separator: ", ")
    }
}
