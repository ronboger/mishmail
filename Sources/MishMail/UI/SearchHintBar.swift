import SwiftUI

/// Under the thread list during a committed search: says which operators
/// only Gmail can apply, with the button that asks Gmail. Empty for every
/// other search.
struct SearchHintBar: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        if let hint = store.searchHint {
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11)).foregroundStyle(Color.notionAccent)
                Text(hint)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(store.serverSearching ? "Searching…" : "Search all of Gmail") {
                    store.searchAllGmail()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 12))
                .disabled(store.serverSearching)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.notionAccent.opacity(0.08))
        }
    }
}
