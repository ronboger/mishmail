import Foundation

/// Selection advance when a row of the Starred section is unstarred but stays
/// in the inbox list.
///
/// Archive/trash use `SelectionAdvance` over full `displayOrder` because the
/// row leaves the list. Unstar is different: the thread remains in inbox, so
/// no leave-list auto-advance runs. On the next regroup the row simply moves
/// to the VIP section or its date group, and list selection follows it —
/// landing the user amid other mail. These helpers restrict advance to the
/// Starred section's own order so unstar behaves like Gmail (next below in
/// section, else above). IMPORTANT-labeled rows that still qualify after
/// `isStarred=false` are not "leaving" and get no advance.
enum PrioritySectionAdvance {
    /// Ids among `targets` that sit in the Starred section and no longer belong
    /// there once unstarred (post-mutation state: isStarred=false).
    static func idsLeavingSection(
        targets: [MailThread],
        sectionIds: Set<String>,
        mode: PrioritySplit.Mode,
        newerThan: Date? = nil
    ) -> Set<String> {
        // .off means no Starred section exists, so no row can leave it.
        guard mode != .off else { return [] }
        var leaving = Set<String>()
        for target in targets {
            guard sectionIds.contains(target.id) else { continue }
            var unstarred = target
            unstarred.isStarred = false
            if !PrioritySplit.pinsAsStarred(
                unstarred, mode: mode, newerThan: newerThan) {
                leaving.insert(target.id)
            }
        }
        return leaving
    }

    /// Where selection/opened detail should land: reuse
    /// `SelectionAdvance.destinations` restricted to the Starred section's
    /// display order (not the full inbox list).
    static func destinations(
        sectionOrder: [String],
        leaving: Set<String>,
        selected: String?,
        opened: String?
    ) -> SelectionAdvance.RemovalDestinations {
        SelectionAdvance.destinations(
            in: sectionOrder,
            removing: leaving,
            selected: selected,
            opened: opened)
    }
}
