import Foundation
import GRDB

/// One Gmail user label. Gmail label ids (`Label_1`, `Label_2`, …) are only
/// unique inside one account, so a filter that can cross accounts must match
/// the account together with the id.
struct AccountLabel: Hashable {
    var accountId: String
    var labelId: String

    /// The labels the unified Labels chip stands for. The chip stores an id
    /// and a name but no account: the name tells apart two accounts that use
    /// the same id for different labels. When no label with that id has the
    /// name (it was renamed), every label with the id counts. Empty for a
    /// system label or an id no account knows.
    static func matching(chipLabelId labelId: String, name: String?,
                         in labels: [LabelRow]) -> [AccountLabel] {
        let sameId = labels.filter { $0.gmailLabelId == labelId }
        let named = sameId.filter { $0.name == name }
        return (named.isEmpty ? sameId : named).map(AccountLabel.init(row:))
    }

    /// The labels `label:<name>` stands for, in every account.
    static func named(_ name: String, in labels: [LabelRow]) -> [AccountLabel] {
        labels.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            .map(AccountLabel.init(row:))
    }

    init(accountId: String, labelId: String) {
        self.accountId = accountId
        self.labelId = labelId
    }

    init(row: LabelRow) {
        self.init(accountId: row.accountId, labelId: row.gmailLabelId)
    }

    /// SQL condition: the thread has at least one of `labels`. `labels` must
    /// not be empty.
    static func condition(anyOf labels: [AccountLabel])
        -> (sql: String, arguments: StatementArguments) {
        let parts = labels.map { _ in """
            (thread.accountId = ? AND EXISTS (
                SELECT 1 FROM thread_label
                WHERE thread_label.threadId = thread.id AND thread_label.labelId = ?))
            """ }
        return ("(\(parts.joined(separator: " OR ")))",
                StatementArguments(labels.flatMap { [$0.accountId, $0.labelId] }))
    }

    static func filter(_ q: QueryInterfaceRequest<MailThread>, anyOf labels: [AccountLabel],
                       exclude: Bool = false) -> QueryInterfaceRequest<MailThread> {
        let (sql, arguments) = condition(anyOf: labels)
        return q.filter(sql: exclude ? "NOT \(sql)" : sql, arguments: arguments)
    }
}
