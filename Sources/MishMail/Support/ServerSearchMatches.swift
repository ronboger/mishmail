import Foundation

/// Thread ids "Search all of Gmail" returned for one committed query.
///
/// Gmail searches message bodies and more; the local index has only subject
/// and addresses. The same local filter would hide most of what Gmail found,
/// so the list adds these threads by id. They belong to their query: any
/// other query, or none, drops them.
struct ServerSearchMatches: Equatable {
    let query: String
    private(set) var ids: [String]

    /// The ids for the search on screen. Empty for every other query.
    func ids(for search: String) -> [String] {
        query == search ? ids : []
    }

    /// The state after Gmail answered `query` while `search` is on screen.
    /// A late answer to an older query is dropped. A second run of the same
    /// query (another account in focus) adds to the first.
    static func recording(_ found: [String], query: String, search: String,
                          current: ServerSearchMatches?) -> ServerSearchMatches? {
        guard query == search else { return current }
        let known = current?.ids(for: query) ?? []
        let seen = Set(known)
        let ids = known + found.filter { !seen.contains($0) }
        return ids.isEmpty ? nil : ServerSearchMatches(query: query, ids: ids)
    }
}
