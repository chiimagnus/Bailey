import SwiftUI

struct SpaceGlyph: View {
    let icon: String
    var size: CGFloat = 14

    var body: some View {
        Group {
            if WorkspaceWindowModel.Space.Symbol(rawValue: icon) != nil {
                Image(systemName: icon)
                    .symbolRenderingMode(.monochrome)
                    .imageScale(.medium)
            } else {
                Text(verbatim: icon)
            }
        }
        .font(.system(size: size, weight: .medium))
        .lineLimit(1)
    }
}

/// The identical tile surrounds the current icon in the list and in the editor.
struct SpaceIconSwatch: View {
    let icon: String
    var side: CGFloat = 32

    var body: some View {
        SpaceGlyph(icon: icon, size: side * 0.53)
            .frame(width: side, height: side)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: side / 4))
            .contentShape(Rectangle())
    }
}

struct SpaceIconButton: View {
    @Binding var icon: String
    @State private var isOpen = false

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            SpaceIconSwatch(icon: icon)
        }
        .buttonStyle(.plain)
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
                .frame(height: mode == .emoji ? 178 : 217)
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
                        .tooltip(item.title)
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
            SpaceGlyph(icon: value, size: 19)
                .frame(width: tileSide, height: tileSide)
                .background(Color.primary.opacity(value == icon ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tooltip(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("bailey.projects.space.icon." + value)
        .accessibilityAddTraits(value == icon ? .isSelected : [])
    }
}
