import SwiftUI

struct XLSXDocumentView: View {
    let data: XLSXDataPreview
    let isFocused: Bool
    let canFocus: () -> Bool
    let onFocused: () -> Void
    let onOpenExternal: () -> Void

    private struct InspectedCell: Identifiable {
        let id = UUID()
        let text: String
    }

    @State private var inspected: InspectedCell?
    @Environment(\.colorScheme) private var appearance
    private let settings = AppSettings.shared
    private let themeChanges = Theme.changes

    private var isActive: Bool { isFocused && data.isGridWindowKey }

    var body: some View {
        let _ = themeChanges.revision
        dataSurface
            .onAppear { data.setFindActive(isActive); data.resume() }
            .onChange(of: isActive) { _, active in data.setFindActive(active) }
            .onDisappear { data.pause(); inspected = nil }
    }

    private var dataSurface: some View {
        VStack(spacing: 0) {
            Group {
                if let error = data.error {
                    VStack(spacing: 9) {
                        ContentUnavailableView(errorMessage(error), systemImage: "tablecells")
                        Button(String(localized: "Open in Default Application", table: "Editor"), action: onOpenExternal)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if data.sheet != nil {
                    let theme = Theme.terminal(dark: appearance == .dark)
                    XLSXNativeGrid(data: data, theme: theme, fontSize: CGFloat(settings.tableFontSize),
                                   canFocus: canFocus, isActive: { isActive },
                                   onFocused: onFocused, onInspect: { inspected = InspectedCell(text: $0) })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .popover(item: $inspected) { value in
                            ScrollView([.vertical, .horizontal]) {
                                Text(value.text)
                                    .font(.system(size: CGFloat(settings.tableFontSize)))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: true, vertical: true)
                                    .padding(12)
                            }
                            .frame(idealWidth: 360, maxWidth: 520, idealHeight: 120, maxHeight: 300)
                            .accessibilityIdentifier("bailey.xlsx.cellValue")
                        }
                        .overlay(alignment: .topTrailing) { findOverlay }
                        .overlay(alignment: .bottom) {
                            if data.copyFailed {
                                Text(String(localized: "This selection is too large to copy.", table: "Editor"))
                                    .font(.callout)
                                    .padding(8)
                                    .background(.regularMaterial, in: .rect(cornerRadius: 8))
                                    .padding(8)
                            }
                        }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let book = data.workbook, let first = book.sheets.first {
                worksheetPicker(book, first: first)
            }
        }
    }

    private func worksheetPicker(_ book: XLSXWorkbook, first: XLSXWorkbook.Sheet) -> some View {
        Picker(String(localized: "Worksheet", table: "Editor"), selection: Binding(
            get: { data.requestedSheet?.id ?? data.sheet?.sheet.id ?? first.id },
            set: { id in
                guard let sheet = book.sheets.first(where: { $0.id == id }) else { return }
                onFocused()
                inspected = nil
                data.prepare(sheet)
            }
        )) {
            ForEach(book.sheets, id: \.id) { sheet in
                Text(sheet.name).tag(sheet.id)
            }
        }
        .labelsHidden()
        .controlSize(.small)
        .accessibilityIdentifier("bailey.xlsx.sheetPicker")
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    @ViewBuilder private var findOverlay: some View {
        if isActive, data.showsFind {
            @Bindable var data = data
            let count = if data.query.isEmpty || !data.searchReady { "" }
                else if let index = data.matchIndex {
                    String(localized: "\(index + 1) of \(data.matches.count)", table: "Editor")
                } else { String(localized: "No matches", table: "Interface") }
            FindWidget(query: $data.query, count: count, hasMatches: data.matchIndex != nil,
                       noResults: !data.query.isEmpty && data.searchReady && data.matches.isEmpty,
                       focusRequest: data.findFocus,
                       canFocus: { isActive && canFocus() && data.grid?.available == true },
                       onFocused: onFocused, navigate: data.navigateFind, dismiss: data.dismissFind,
                       restoreFocus: { [weak data] in
                           DispatchQueue.main.async {
                               guard let data, !data.showsFind, isActive, canFocus() else { return }
                               data.grid?.focus()
                           }
                       }, options: { EmptyView() }, replacement: { _, _ in EmptyView() })
        }
    }

    private func errorMessage(_ error: XLSXDataError) -> String {
        switch error {
        case .limit: String(localized: "This worksheet is too large to read.", table: "Editor")
        case .malformed: String(localized: "Could not read worksheet data.", table: "Editor")
        case .noVisibleWorksheet: String(localized: "This workbook has no visible worksheets.", table: "Editor")
        }
    }
}
