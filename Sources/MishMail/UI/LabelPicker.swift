import SwiftUI

/// Gmail-style "l" label picker for the checked threads, else the selected
/// one: type to filter,
/// up/down to move, Enter/Space or click to toggle, Esc to close.
/// (Space only toggles after arrow navigation; while typing it stays a
/// literal space so multi-word label names remain searchable.)
///
/// The highlight index lives in LabelPickerState and is driven by the
/// window-level key monitor in ContentView — the text field's field editor
/// consumes arrow and Return events before SwiftUI's onKeyPress ever sees
/// them, so handling them here doesn't work while the field is focused.
/// (That's also why there's no .onSubmit: Return is committed by the
/// monitor, which sees the event first regardless of focus.)
struct LabelPicker: View {
    @Environment(MailStore.self) var store
    // `store.selectedThread` reads selection, which no longer publishes
    // through MailStore (it lives on ListFocusState). Observe listFocus so a
    // focus-only change can't leave this body stale. Cheap: the picker is
    // mounted only while open.
    @EnvironmentObject var listFocus: ListFocusState
    // Observed separately from MailStore so per-keystroke query/highlight
    // changes re-render only this view, not the whole window.
    @ObservedObject var picker: LabelPickerState
    @FocusState private var focused: Bool

    /// Stable id for the "Create …" row so ScrollViewReader can find it
    /// after the filtered list shrinks (index-based ids churn under filter).
    private static let createRowID = "label-picker-create"

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.2)
                .ignoresSafeArea()
                .onTapGesture { store.mailboxOverlay = nil }

            let targets = store.labelPickerTargets
            if !targets.isEmpty {
                let accountIds = LabelAssignment.accounts(of: targets)
                let labels = store.labelPickerChoices(for: targets)
                // The "Create …" row sits after the matches and is reachable
                // with the same up/down highlight.
                let createName = store.labelPickerCreateName(for: targets)
                let rowCount = labels.count + (createName != nil ? 1 : 0)
                let highlighted = min(picker.highlight, max(rowCount - 1, 0))
                VStack(spacing: 0) {
                    TextField("Label as…", text: $picker.query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .padding(12)
                        .focused($focused)
                    if let caption = caption(for: targets, accountIds: accountIds) {
                        Text(caption)
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.bottom, 6)
                    }
                    Divider()
                    ScrollViewReader { proxy in
                        ScrollView {
                            // Eager VStack (not LazyVStack): the Labels filter
                            // chip uses the same pattern. Lazy stacks + index
                            // scrollTo leave rows past the fold unmaterialized,
                            // so typing a name for a label further down looked
                            // empty even when the filter matched.
                            VStack(spacing: 0) {
                                ForEach(Array(labels.enumerated()), id: \.element.id) { idx, label in
                                    HStack(spacing: 8) {
                                        Image(systemName: Self.icon(label.state))
                                            .foregroundStyle(label.state == .none ? .secondary : Color.notionAccent)
                                        Circle().fill(store.labelTint(label.name, account: label.accountId))
                                            .frame(width: 8, height: 8)
                                        Text(LabelSearch.highlighted(label.name, query: picker.query))
                                            .font(.system(size: 13))
                                        Spacer()
                                        // Labels apply per account: say
                                        // before the click who is left out.
                                        if label.eligible < targets.count {
                                            Text("\(label.eligible) of \(targets.count)")
                                                .font(.caption).foregroundStyle(.secondary)
                                                .monospacedDigit()
                                        }
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(idx == highlighted ? Color.notionAccent.opacity(0.18) : .clear)
                                    .contentShape(Rectangle())
                                    .onTapGesture { store.pickLabel(label, for: targets) }
                                    .onHover { if $0 { picker.highlight = idx } }
                                    .id(label.id)
                                }
                                if let createName {
                                    HStack(spacing: 8) {
                                        Image(systemName: "plus.circle")
                                            .foregroundStyle(highlighted == labels.count ? Color.notionAccent : .secondary)
                                        Text("Create “\(createName)”").font(.system(size: 13))
                                        Spacer()
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(highlighted == labels.count ? Color.notionAccent.opacity(0.18) : .clear)
                                    .contentShape(Rectangle())
                                    .onTapGesture { store.createLabelAndApply(name: createName, targets: targets) }
                                    .onHover { if $0 { picker.highlight = labels.count } }
                                    .id(Self.createRowID)
                                }
                                if labels.isEmpty, createName == nil {
                                    Text("No labels in \(accountIds.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
                                        .padding(12)
                                }
                                // A matching label on another account can't be
                                // applied here — say so instead of silently
                                // dropping it from the results.
                                if let other = store.labelPickerOtherAccountMatch(excluding: accountIds) {
                                    Text("“\(other.name)” is a label in \(other.accountId) — labels apply per account")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 12).padding(.vertical, 6)
                                }
                            }
                        }
                        .frame(maxHeight: 260)
                        .onChange(of: picker.highlight) {
                            // Keep the monitor-driven index in bounds and visible.
                            if picker.highlight > max(rowCount - 1, 0) {
                                picker.highlight = max(rowCount - 1, 0)
                            }
                            scrollToHighlighted(proxy, labels: labels, createName: createName,
                                                highlight: picker.highlight)
                        }
                        .onChange(of: picker.query) {
                            // Typing resets selection to the first match. Must
                            // scroll even when highlight was already 0 — otherwise
                            // a prior mouse-wheel offset leaves the short
                            // filtered list above the viewport (blank picker).
                            picker.highlight = 0
                            // Defer until after the filtered ForEach commits so
                            // the stable row id exists for scrollTo.
                            DispatchQueue.main.async {
                                scrollToHighlighted(proxy, labels: store.labelPickerChoices(for: targets),
                                                    createName: store.labelPickerCreateName(for: targets),
                                                    highlight: 0)
                            }
                        }
                    }
                    Divider()
                    // Spell out the keyboard model: Enter toggles the
                    // highlighted label (or creates, on the Create row).
                    let enterVerb = highlighted == labels.count && createName != nil ? "create" : "toggle"
                    HStack(spacing: 10) {
                        Text("↑↓ select")
                        Text("⏎ \(enterVerb)")
                        Text("esc close")
                        Spacer()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .frame(width: 380)
                .shadow(radius: 24)
                .padding(.top, 130)
                .onAppear { focused = true }
                .onChange(of: focused) {
                    // When the field finally wins focus, macOS selects all —
                    // the next keystroke would replace text the key monitor
                    // already routed into the query. Park the caret at the end.
                    guard focused, !picker.query.isEmpty else { return }
                    DispatchQueue.main.async {
                        if let editor = NSApp.keyWindow?.fieldEditor(false, for: nil) as? NSTextView {
                            editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
                        }
                    }
                }
            }
        }
    }

    /// Which threads the picker acts on. Nil when it is plain: one thread,
    /// one account.
    private func caption(for targets: [MailThread], accountIds: [String]) -> String? {
        var parts: [String] = []
        if picker.bulkTargets != nil {
            parts.append(targets.count == 1 ? "1 selected conversation"
                                            : "\(targets.count) selected conversations")
        }
        if store.accounts.count > 1 { parts.append(accountIds.joined(separator: ", ")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func icon(_ state: LabelAssignment.State) -> String {
        switch state {
        case .none: return "square"
        case .some: return "minus.square.fill"
        case .all: return "checkmark.square.fill"
        }
    }

    /// Scroll the list so the highlighted row (label or Create) is visible.
    private func scrollToHighlighted(_ proxy: ScrollViewProxy, labels: [LabelAssignment.Choice],
                                     createName: String?, highlight: Int) {
        let rowCount = labels.count + (createName != nil ? 1 : 0)
        guard rowCount > 0 else { return }
        let idx = min(max(highlight, 0), rowCount - 1)
        if idx < labels.count {
            proxy.scrollTo(labels[idx].id, anchor: .center)
        } else {
            proxy.scrollTo(Self.createRowID, anchor: .center)
        }
    }
}
