import Foundation

/// The line under the results of a committed search that has operators only
/// Gmail can apply.
enum SearchHint {
    /// Nil when the local cache answers the whole query, and once Gmail's own
    /// matches are in the list.
    static func text(for search: String, hasGmailMatches: Bool) -> String? {
        guard !hasGmailMatches else { return nil }
        let query = SearchQuery.parse(search)
        guard !query.unsupported.isEmpty else { return nil }
        let operators = query.unsupported.map { "“\($0)”" }.joined(separator: ", ")
        return query.needsGmail
            ? "Only Gmail can search for \(operators)."
            : "These results ignore \(operators). Only Gmail can apply it."
    }
}
