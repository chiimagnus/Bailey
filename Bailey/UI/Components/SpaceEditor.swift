import SwiftUI

struct SpaceEditorDraft: Identifiable {
    let id = UUID()
    let space: WorkspaceWindowModel.Space?
    var name: String
    var icon: String

    init(space: WorkspaceWindowModel.Space?) {
        self.space = space
        name = space?.name ?? ""
        icon = space?.icon ?? WorkspaceWindowModel.Space.defaultIcon
    }

    var canSave: Bool {
        space?.name.isEmpty == true || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func save(to owner: WorkspaceWindowModel) {
        guard canSave, !owner.isClosed else { return }
        if let space { owner.updateSpace(space.id, name: name, icon: icon) }
        else { owner.addSpace(named: name, icon: icon) }
    }
}

struct SpaceEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: SpaceEditorDraft
    let owner: WorkspaceWindowModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.space == nil
                 ? String(localized: "New Space…", table: "Sidebar")
                 : String(localized: "Edit Space…", table: "Sidebar"))
                .font(.headline)
            Form {
                Section { SpaceEditorFields(draft: $draft) }
            }
            .formStyle(.grouped)
            .frame(height: 116)
            HStack {
                Spacer()
                Button(String(localized: "Cancel", table: "Sidebar")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save Space", table: "Sidebar")) {
                    dismiss()
                    draft.save(to: owner)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.canSave)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

struct SpaceEditorFields: View {
    @Binding var draft: SpaceEditorDraft

    var body: some View {
        TextField(String(localized: "Space Name", table: "Sidebar"), text: $draft.name,
                  prompt: draft.space.map { Text($0.displayName) })
            .autocorrectionDisabled()
            .accessibilityIdentifier("bailey.projects.space.name")
        LabeledContent(String(localized: "Space Icon", table: "Sidebar")) {
            SpaceIconButton(icon: $draft.icon)
        }
    }
}

struct SpaceGlyph: View {
    let icon: String

    init(icon: String) { self.icon = icon }
    init(space: WorkspaceWindowModel.Space) { self.init(icon: space.icon) }

    var body: some View {
        if let symbol = WorkspaceWindowModel.Space.Symbol(rawValue: icon) {
            Image(systemName: symbol.rawValue)
        } else {
            Text(verbatim: icon)
        }
    }
}

private struct SpaceIconButton: View {
    @Binding var icon: String
    @State private var isOpen = false

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            SpaceGlyph(icon: icon)
                .font(.system(size: 17))
                .frame(width: 26, height: 24)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(String(localized: "Space Icon", table: "Sidebar"))
        .accessibilityValue(WorkspaceWindowModel.Space.Symbol(rawValue: icon)?.title ?? icon)
        .accessibilityIdentifier("bailey.projects.space.iconPicker")
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            SpaceIconPicker(icon: icon) { value in
                icon = value
                isOpen = false
            }
        }
    }
}

private struct SpaceIconPicker: View {
    enum Mode: String, CaseIterable {
        case emoji, icon
        var title: String {
            switch self {
            case .emoji: "Emoji"
            case .icon: String(localized: "Icon", table: "Sidebar")
            }
        }
    }

    private enum Category: CaseIterable {
        case people, nature, food, activities, travel, objects, symbols, flags

        var groupNames: [String] {
            switch self {
            case .people: ["Smileys & Emotion", "People & Body", "Component"]
            case .nature: ["Animals & Nature"]
            case .food: ["Food & Drink"]
            case .activities: ["Activities"]
            case .travel: ["Travel & Places"]
            case .objects: ["Objects"]
            case .symbols: ["Symbols"]
            case .flags: ["Flags"]
            }
        }

        var image: String {
            switch self {
            case .people: "face.smiling"
            case .nature: "sun.max"
            case .food: "cup.and.saucer"
            case .activities: "sportscourt"
            case .travel: "car"
            case .objects: "gift"
            case .symbols: "heart"
            case .flags: "flag"
            }
        }

        var title: String {
            switch self {
            case .people: String(localized: "Smileys & People", table: "Sidebar")
            case .nature: String(localized: "Animals & Nature", table: "Sidebar")
            case .food: String(localized: "Food & Drink", table: "Sidebar")
            case .activities: String(localized: "Activities", table: "Sidebar")
            case .travel: String(localized: "Travel & Places", table: "Sidebar")
            case .objects: String(localized: "Objects", table: "Sidebar")
            case .symbols: String(localized: "Symbols", table: "Sidebar")
            case .flags: String(localized: "Flags", table: "Sidebar")
            }
        }
    }

    let icon: String
    let onSelect: (String) -> Void
    @State private var mode: Mode
    @State private var query = ""
    @State private var category: Category?
    private let tileSide: CGFloat = 30
    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 2), count: 8)

    init(icon: String, onSelect: @escaping (String) -> Void) {
        self.icon = icon
        self.onSelect = onSelect
        let isCustomSymbol = WorkspaceWindowModel.Space.Symbol(rawValue: icon) != nil
            && icon != WorkspaceWindowModel.Space.defaultIcon
        _mode = State(initialValue: isCustomSymbol ? .icon : .emoji)
    }

    var body: some View {
        let emoji = mode == .emoji ? emojiMatches : []
        let symbols = mode == .icon ? symbolMatches : []
        VStack(spacing: 0) {
            TextField(
                mode == .emoji ? String(localized: "Search Emoji", table: "Sidebar")
                    : String(localized: "Search Icons", table: "Sidebar"),
                text: $query
            )
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.leading)
            .autocorrectionDisabled()
            .accessibilityIdentifier("bailey.projects.space.emojiSearch")
            .onSubmit {
                let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if let value = WorkspaceWindowModel.Space.validatedIcon(text),
                   (WorkspaceWindowModel.Space.Symbol(rawValue: value) == nil) == (mode == .emoji) {
                    onSelect(value)
                }
            }
            .padding(10)

            ScrollViewReader { scroll in
                ScrollView {
                    Color.clear.frame(height: 0).id("top")
                    LazyVGrid(columns: columns, spacing: 2) {
                        if mode == .emoji {
                            ForEach(emoji) { entry in
                                tile(entry.glyph, label: entry.name)
                            }
                        } else {
                            ForEach(symbols, id: \.self) { symbol in
                                tile(symbol.rawValue, label: symbol.title)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .frame(height: 178)
                .accessibilityIdentifier("bailey.projects.space.iconGrid")
                .overlay {
                    if emoji.isEmpty && symbols.isEmpty {
                        Text(String(localized: "No matches", table: "Sidebar"))
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: category) { scroll.scrollTo("top", anchor: .top) }
                .onChange(of: query) { scroll.scrollTo("top", anchor: .top) }
                .onChange(of: mode) { scroll.scrollTo("top", anchor: .top) }
            }
            if mode == .emoji {
                Divider()
                HStack(spacing: 2) {
                    ForEach(Category.allCases, id: \.self) { item in
                        Button {
                            query = ""
                            category = item == category ? nil : item
                        } label: {
                            Image(systemName: item.image)
                                .frame(width: tileSide, height: 26)
                                .background(Color.primary.opacity(category == item ? 0.10 : 0),
                                            in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(item.title)
                        .accessibilityLabel(item.title)
                        .accessibilityAddTraits(category == item ? .isSelected : [])
                    }
                }
                .padding(6)
            }
            Divider()
            Picker(String(localized: "Space Icon", table: "Sidebar"), selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { item in
                    Text(item.title).tag(item)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: mode) { query = "" }
            .padding(10)
        }
        .frame(width: 280)
    }

    private var emojiMatches: [SpaceEmojiCatalog.Entry] {
        let matches = SpaceEmojiCatalog.matching(query)
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let category else { return matches }
        return matches.filter { category.groupNames.contains($0.group) }
    }

    private var symbolMatches: [WorkspaceWindowModel.Space.Symbol] {
        let symbols = WorkspaceWindowModel.Space.Symbol.allCases
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return symbols }
        return symbols.filter {
            $0.title.localizedCaseInsensitiveContains(text) || $0.rawValue.localizedCaseInsensitiveContains(text)
        }
    }

    private func tile(_ value: String, label: String) -> some View {
        Button { onSelect(value) } label: {
            SpaceGlyph(icon: value)
                .font(.system(size: 19))
                .frame(width: tileSide, height: tileSide)
                .background(Color.primary.opacity(value == icon ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("bailey.projects.space.icon." + value)
        .accessibilityAddTraits(value == icon ? .isSelected : [])
    }
}
