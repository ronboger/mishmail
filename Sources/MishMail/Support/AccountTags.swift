import Foundation

/// The short name that tells accounts apart on a row of the unified list.
///
/// The user's own label ("Work") when there is one. Otherwise the name in the
/// address's domain ("berkeley"), then the full domain, or the local part when
/// two accounts share the domain. Google's
/// profile name is not used: it is the same person's name on every account.
enum AccountTags {
    struct Source: Equatable {
        let id: String           // email address
        let displayName: String
        let senderName: String
    }

    /// Account id → tag. Empty with fewer than two accounts: nothing to tell
    /// apart. Two accounts never get the same tag.
    static func titles(for accounts: [Source]) -> [String: String] {
        guard accounts.count > 1 else { return [:] }
        var candidates: [[String]] = []
        for account in accounts {
            let label = account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = account.id.split(separator: "@", maxSplits: 1).map(String.init)
            var options: [String] = []
            if !label.isEmpty, label != account.id, label != account.senderName {
                options.append(label)
            }
            if parts.count == 2 { options += [domainName(parts[1]), parts[1], parts[0]] }
            options.append(account.id)
            candidates.append(options)
        }
        // Move every member of a clash to its next option together, so two
        // accounts on one domain both show their local part.
        var level = Array(repeating: 0, count: accounts.count)
        while true {
            let current = candidates.indices.map { candidates[$0][level[$0]].lowercased() }
            let counts = Dictionary(current.map { ($0, 1) }, uniquingKeysWith: +)
            var moved = false
            for i in candidates.indices
            where counts[current[i]]! > 1 && level[i] + 1 < candidates[i].count {
                level[i] += 1
                moved = true
            }
            if !moved { break }
        }
        return Dictionary(
            accounts.indices.map { (accounts[$0].id, candidates[$0][level[$0]]) },
            uniquingKeysWith: { first, _ in first })
    }

    /// "eecs.berkeley.edu" → "berkeley", "ox.ac.uk" → "ox".
    private static func domainName(_ domain: String) -> String {
        let parts = domain.split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return domain }
        let second = parts[parts.count - 2]
        let isRegistry = ["ac", "co", "com", "edu", "gov", "net", "org"].contains(second)
        return isRegistry && parts.count >= 3 ? parts[parts.count - 3] : second
    }
}
