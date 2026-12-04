import AppKit
import SwiftUI

struct ImageAnnotationToolbar: View {
    let document: ImageAnnotationDocument
    let focusCanvas: () -> Void
    let export: () -> Void

    private let drawingTools: [ImageAnnotationTool] = [
        .select, .rectangle, .filledRectangle, .ellipse, .line, .arrow, .text,
        .pixelate, .blur, .spotlight, .number, .pen, .highlight, .blackout
    ]
    private let compactTools: [ImageAnnotationTool] = [
        .select, .rectangle, .ellipse, .arrow, .text, .pixelate, .pen
    ]
    private let strokeWidths: [CGFloat] = [1, 3, 7, 10, 15, 25]

    var body: some View {
        Group {
            if let crop = document.cropDraft {
                ViewThatFits(in: .horizontal) {
                    cropControls(crop)
                    ScrollView(.horizontal) { cropControls(crop) }
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) { toolStrip(drawingTools); Spacer(minLength: 8); actions }
                    HStack(spacing: 0) { toolStrip(compactTools); Spacer(minLength: 8); actions }
                    HStack(spacing: 0) {
                        toolStrip(compactTools.filter { $0 != .pen })
                        Spacer(minLength: 8)
                        actions
                    }
                    VStack(spacing: 6) {
                        ViewThatFits(in: .horizontal) {
                            toolStrip(compactTools)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 24, maximum: 24), spacing: 3)], spacing: 3) {
                                toolButton(.crop)
                                toolButtons(compactTools)
                            }
                        }
                        ViewThatFits(in: .horizontal) {
                            actions
                            ScrollView(.horizontal) { actions }
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .disabled(!document.canMutate)
        .buttonStyle(.borderless)
    }

    private func cropControls(_ crop: CGRect) -> some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(ImageCropRatio.allCases, id: \.self) { ratio in
                    Button {
                        document.setCropRatio(ratio)
                        focusCanvas()
                    } label: {
                        if document.cropRatio == ratio { Label(ratio.label, systemImage: "checkmark") }
                        else { Text(ratio.label) }
                    }
                }
            } label: {
                Text(document.cropRatio.label)
            }
            .fixedSize()
            .accessibilityLabel(String(localized: "Crop Aspect Ratio", table: "Editor"))
            .help(String(localized: "Hold ⌘ to turn off snapping temporarily.", table: "Editor"))
            .accessibilityIdentifier("bailey.annotation.crop.ratio")
            Text(verbatim: "\(Int(crop.width)) × \(Int(crop.height)) px")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("bailey.annotation.crop.size")
            Button {
                document.resetCrop()
                focusCanvas()
            } label: { Image(systemName: "arrow.counterclockwise") }
                .help(String(localized: "Reset Crop", table: "Editor"))
            .accessibilityIdentifier("bailey.annotation.crop.reset")
            Button(String(localized: "Cancel", table: "Editor")) {
                document.cancelCrop()
                focusCanvas()
            }
            .accessibilityIdentifier("bailey.annotation.crop.cancel")
            Button(String(localized: "Apply Crop", table: "Editor")) {
                document.applyCrop()
                focusCanvas()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("bailey.annotation.crop.apply")
        }
        .fixedSize()
    }

    private func toolStrip(_ visible: [ImageAnnotationTool]) -> some View {
        HStack(spacing: 5) {
            toolButton(.crop)
                .padding(2)
                .background(.primary.opacity(0.06), in: .capsule)
            HStack(spacing: 2) { toolButtons(visible) }
                .padding(2)
                .background(.primary.opacity(0.06), in: .capsule)
        }
        .fixedSize()
    }

    private func toolButton(_ tool: ImageAnnotationTool) -> some View {
        Button {
            document.tool = tool
            focusCanvas()
        } label: {
            Image(systemName: tool.symbol)
                .frame(width: 24, height: 24)
                .background(document.tool == tool ? Color.accentColor.opacity(0.22) : .clear,
                            in: .capsule)
                .contentShape(.rect)
        }
        .help(Text(verbatim: tool.hint))
        .accessibilityLabel(tool.title)
        .accessibilityAddTraits(document.tool == tool ? .isSelected : [])
        .accessibilityIdentifier("bailey.annotation.tool." + tool.rawValue)
        .disabled(document.textEdit != nil)
    }

    @ViewBuilder private func toolButtons(_ visible: [ImageAnnotationTool]) -> some View {
        let overflow = drawingTools.filter { !visible.contains($0) }
        ForEach(visible, id: \.self) { toolButton($0) }
        Menu {
            ForEach(overflow, id: \.self) { tool in
                Button {
                    document.tool = tool
                    focusCanvas()
                } label: {
                    Label(tool.title, systemImage: document.tool == tool ? "checkmark" : tool.symbol)
                }
                .help(Text(verbatim: tool.hint))
            }
            Divider()
            Button(String(localized: "Undo", table: "Editor")) { document.undoManager.undo() }
                .disabled(!document.undoManager.canUndo)
            Button(String(localized: "Redo", table: "Editor")) { document.undoManager.redo() }
                .disabled(!document.undoManager.canRedo)
            Button(String(localized: "Delete Selection", table: "Editor")) { document.removeSelection() }
                .disabled(document.canvasSelection.isEmpty)
            if document.state.crop != nil {
                Button(String(localized: "Reset Crop", table: "Editor")) { document.resetCrop() }
            }
            Divider()
            Button(String(localized: "Cancel", table: "Editor")) { document.cancel() }
        } label: {
            let active = overflow.contains(document.tool)
            Image(systemName: active ? document.tool.symbol : "ellipsis.circle")
                .frame(width: 24, height: 24)
                .background(active ? Color.accentColor.opacity(0.22) : .clear, in: .capsule)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(String(localized: "More Annotation Tools", table: "Editor"))
        .accessibilityIdentifier("bailey.annotation.tool.more")
        .disabled(document.textEdit != nil)
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if document.canEditColor {
                ImageAnnotationColorPicker(document: document, focusCanvas: focusCanvas)
                    .disabled(document.textEdit != nil)
            }
            if document.canEditTextStyle {
                Menu {
                    ForEach([10, 13, 16, 20, 24, 30, 36, 48, 72, 96, 144, 216, 288], id: \.self) { size in
                        Button {
                            document.setFontSize(CGFloat(size))
                            focusCanvas()
                        } label: {
                            let title = "\(size) pt"
                            if document.fontSize == CGFloat(size) { Label(title, systemImage: "checkmark") }
                            else { Text(title) }
                        }
                    }
                } label: { Text(verbatim: "\(Int(document.fontSize)) pt") }
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "Annotation Font Size", table: "Editor"))
                .accessibilityLabel(String(localized: "Annotation Font Size", table: "Editor"))
                .accessibilityValue("\(Int(document.fontSize)) pt")
                .accessibilityIdentifier("bailey.annotation.fontSize")
                .disabled(document.textEdit != nil)
                Menu {
                    ForEach(ImageAnnotationTextStyle.choices, id: \.self) { style in
                        Button {
                            document.setTextStyle(style)
                            focusCanvas()
                        } label: {
                            if document.textStyle == style { Label(style.title, systemImage: "checkmark") }
                            else { Text(style.title) }
                        }
                    }
                } label: { Image(systemName: "textformat.size") }
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(String(localized: "Annotation Text Style", table: "Editor"))
                .accessibilityValue(document.textStyle.title)
                .accessibilityIdentifier("bailey.annotation.textStyle")
                .disabled(document.textEdit != nil)
            }
            if document.canEditStrokeWidth {
                Menu {
                    ForEach(strokeWidths, id: \.self) { width in
                        let title = "\(Int(width)) px"
                        Button {
                            document.setStrokeWidth(width)
                            focusCanvas()
                        } label: {
                            Label { Text(verbatim: title) } icon: { strokeSample(width) }
                                .labelStyle(.iconOnly)
                        }
                        .help(Text(verbatim: title))
                        .accessibilityLabel(Text(verbatim: title))
                        .accessibilityIdentifier("bailey.annotation.strokeWidth.\(Int(width))")
                    }
                } label: { strokeSample(document.strokeWidth).resizable().frame(width: 24, height: 24) }
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "Annotation Stroke Width", table: "Editor"))
                .accessibilityLabel(String(localized: "Annotation Stroke Width", table: "Editor"))
                .accessibilityValue(Double(document.strokeWidth).formatted(.number.precision(.fractionLength(0...1))) + " px")
                .accessibilityIdentifier("bailey.annotation.strokeWidth")
                .disabled(document.textEdit != nil)
            }
            if document.canEditArrowStyle {
                Menu {
                    ForEach(ImageAnnotationArrowStyle.allCases, id: \.self) { style in
                        Button {
                            document.setArrowStyle(style)
                            focusCanvas()
                        } label: {
                            Label(style.title, systemImage: document.arrowStyle == style ? "checkmark" : style.symbol)
                        }
                    }
                } label: { Image(systemName: document.arrowStyle.symbol) }
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "Annotation Arrow Style", table: "Editor"))
                .accessibilityLabel(String(localized: "Annotation Arrow Style", table: "Editor"))
                .accessibilityValue(document.arrowStyle.title)
                .accessibilityIdentifier("bailey.annotation.arrowStyle")
                .disabled(document.textEdit != nil)
            }
            Button {
                document.finish()
            } label: {
                Image(systemName: "checkmark")
            }
                .help(String(localized: "Finish Annotations", table: "Editor"))
                .accessibilityLabel(String(localized: "Finish Annotations", table: "Editor"))
                .disabled(document.textEdit != nil)
            Button(String(localized: "Save As…", table: "Editor"), action: export)
                .buttonStyle(.borderedProminent)
                .help(String(localized: "Export Annotated Image…", table: "Editor"))
                .accessibilityIdentifier("bailey.annotation.export")
                .disabled(document.textEdit != nil)
        }
        .fixedSize()
    }

    private func strokeSample(_ width: CGFloat) -> Image {
        let thickness = min(7, max(1, (width.squareRoot() * 1.4).rounded(.down)))
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { @Sendable rect in
            let path = NSBezierPath()
            path.move(to: CGPoint(x: rect.minX + rect.width * 0.25, y: rect.minY + rect.height * 0.25))
            path.line(to: CGPoint(x: rect.minX + rect.width * 0.75, y: rect.minY + rect.height * 0.75))
            path.lineWidth = thickness * min(rect.width, rect.height) / 32
            path.lineCapStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return Image(nsImage: image)
    }
}

private struct ImageAnnotationColorPicker: View {
    let document: ImageAnnotationDocument
    let focusCanvas: () -> Void
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Circle().fill(Color(cgColor: document.color.cgColor))
                .overlay { Circle().strokeBorder(.secondary, lineWidth: 1) }
                .frame(width: 16, height: 16)
                .padding(4)
        }
        .help(String(localized: "Annotation Color", table: "Editor"))
        .accessibilityLabel(String(localized: "Annotation Color", table: "Editor"))
        .accessibilityValue(document.color.title)
        .accessibilityIdentifier("bailey.annotation.color")
        .popover(isPresented: $isPresented) {
            VStack(spacing: 6) {
                ForEach(ImageAnnotationColor.allCases, id: \.self) { color in
                    let selected = document.color.cgColor == color.cgColor
                    Button {
                        document.color = color
                        isPresented = false
                        focusCanvas()
                    } label: {
                        Circle().fill(Color(cgColor: color.cgColor))
                            .frame(width: 22, height: 22)
                            .padding(3)
                            .overlay {
                                Circle().strokeBorder(selected ? Color.primary : .secondary.opacity(0.3),
                                                      lineWidth: selected ? 2 : 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .help(color.title)
                    .accessibilityLabel(color.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("bailey.annotation.color." + color.rawValue)
                }
                Divider().frame(width: 28)
                ColorPicker(String(localized: "Custom Color…", table: "Editor"), selection: Binding(
                    get: { document.color.cgColor },
                    set: { if let color = ImageAnnotationColor(cgColor: $0) { document.color = color } }
                ))
                .labelsHidden()
                .controlSize(.large)
                .frame(width: 28, height: 28)
                .overlay {
                    Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red],
                                                  center: .center))
                        .frame(width: 28, height: 28)
                        .allowsHitTesting(false)
                }
                .clipShape(.circle)
                .help(String(localized: "Custom Color…", table: "Editor"))
                .accessibilityLabel(String(localized: "Custom Color…", table: "Editor"))
                .accessibilityIdentifier("bailey.annotation.color.custom")
            }
            .padding(8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("bailey.annotation.color.palette")
        }
    }
}

struct ImageAnnotationTextEntry: View {
    let document: ImageAnnotationDocument
    let focusCanvas: () -> Void
    @FocusState private var textFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                TextField(String(localized: "Annotation Text", table: "Editor"), text: Binding(
                    get: { document.textEdit?.text ?? "" },
                    set: { document.textEdit?.text = $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .focused($textFocused)
                .onSubmit(commit)
                .accessibilityIdentifier("bailey.annotation.text.entry")
                Button(action: cancel) { Image(systemName: "xmark") }
                    .accessibilityLabel(String(localized: "Cancel", table: "Editor"))
                Button(action: commit) { Image(systemName: "checkmark") }
                    .accessibilityLabel(String(localized: "Add Text", table: "Editor"))
                    .disabled(document.textEdit?.text.isEmpty != false)
            }
            if let error = document.textError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .buttonStyle(.borderless)
        .padding(6)
        .background(.regularMaterial, in: .rect(cornerRadius: 8))
        .disabled(!document.canMutate)
        .defaultFocus($textFocused, true)
        .task {
            await Task.yield()
            if !Task.isCancelled, document.textEdit != nil { textFocused = true }
        }
        .onExitCommand(perform: cancel)
    }

    private func commit() {
        document.commitText()
        if document.textEdit == nil { focusCanvas() }
    }

    private func cancel() {
        document.cancelText()
        focusCanvas()
    }
}

private extension ImageAnnotationTextStyle {
    var title: String {
        switch self {
        case .standard: String(localized: "Standard", table: "Editor")
        case .rounded: String(localized: "Rounded", table: "Editor")
        case .outline: String(localized: "Outlined", table: "Editor")
        case .mono: String(localized: "Mono", table: "Editor")
        case .box: String(localized: "Box", table: "Editor")
        case .monoBox: String(localized: "Mono Box", table: "Editor")
        case .roundedBox: String(localized: "Rounded Box", table: "Editor")
        case .plain: String(localized: "Plain Text", table: "Editor")
        case .bold: String(localized: "Bold Text", table: "Editor")
        case .monospaced: String(localized: "Monospaced Text", table: "Editor")
        case .outlined: String(localized: "Outlined Text", table: "Editor")
        case .darkLabel: String(localized: "Dark Label", table: "Editor")
        case .lightLabel: String(localized: "Light Label", table: "Editor")
        case .colorLabel: String(localized: "Color Label", table: "Editor")
        }
    }
}

private extension ImageAnnotationArrowStyle {
    var title: String {
        switch self {
        case .standard: String(localized: "Standard", table: "Editor")
        case .fancy: String(localized: "Fancy", table: "Editor")
        case .curved: String(localized: "Curved", table: "Editor")
        case .double: String(localized: "Double", table: "Editor")
        }
    }

    var symbol: String {
        switch self {
        case .standard: "arrow.up.right"
        case .fancy: "location.fill"
        case .curved: "arrow.turn.up.right"
        case .double: "arrow.up.left.and.arrow.down.right"
        }
    }
}

private extension ImageCropRatio {
    var label: String {
        switch self {
        case .free: String(localized: "Freeform", table: "Editor")
        case .original: String(localized: "Original Aspect Ratio", table: "Editor")
        case .square: "1:1"
        case .standard: "4:3"
        case .widescreen: "16:9"
        }
    }
}

extension ImageAnnotationTool {
    var shortcut: String? {
        switch self {
        case .select: "v"
        case .pen: "p"
        case .arrow: "a"
        case .rectangle: "r"
        case .ellipse: "e"
        case .text: "t"
        case .number: "n"
        case .blur: "b"
        case .pixelate: "m"
        case .crop: "c"
        case .line: "l"
        case .filledRectangle: "f"
        case .highlight: "h"
        case .spotlight: "s"
        case .blackout: "x"
        case .openArrow, .doubleArrow, .curvedArrow: nil
        }
    }

    fileprivate var hint: String {
        if let shortcut { return "\(title) (\(shortcut.uppercased()))" }
        return title
    }

    fileprivate var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .pen: "pencil.tip"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .text: "textformat"
        case .number: "1.circle"
        case .blur: "drop"
        case .pixelate: "square.grid.3x3"
        case .crop: "crop"
        case .line: "line.diagonal"
        case .filledRectangle: "rectangle.fill"
        case .highlight: "highlighter"
        case .spotlight: "scope"
        case .blackout: "eye.slash"
        case .openArrow: "arrow.up.right"
        case .doubleArrow: "arrow.up.left.and.arrow.down.right"
        case .curvedArrow: "arrow.turn.up.right"
        }
    }

    fileprivate var title: String {
        switch self {
        case .pen: String(localized: "Pen", table: "Editor")
        case .select: String(localized: "Select Annotation", table: "Editor")
        case .arrow: String(localized: "Arrow", table: "Editor")
        case .rectangle: String(localized: "Rectangle", table: "Editor")
        case .ellipse: String(localized: "Ellipse", table: "Editor")
        case .text: String(localized: "Text", table: "Editor")
        case .number: String(localized: "Number", table: "Editor")
        case .blur: String(localized: "Blur", table: "Editor")
        case .pixelate: String(localized: "Pixelate", table: "Editor")
        case .crop: String(localized: "Crop", table: "Editor")
        case .line: String(localized: "Line", table: "Editor")
        case .filledRectangle: String(localized: "Filled Rectangle", table: "Editor")
        case .highlight: String(localized: "Highlighter", table: "Editor")
        case .spotlight: String(localized: "Spotlight", table: "Editor")
        case .blackout: String(localized: "Blackout", table: "Editor")
        case .openArrow: String(localized: "Open Arrow", table: "Editor")
        case .doubleArrow: String(localized: "Double-Headed Arrow", table: "Editor")
        case .curvedArrow: String(localized: "Curved Arrow", table: "Editor")
        }
    }
}

private extension ImageAnnotationColor {
    var title: String {
        switch self {
        case .red: String(localized: "Red", table: "Editor")
        case .orange: String(localized: "Orange", table: "Editor")
        case .yellow: String(localized: "Yellow", table: "Editor")
        case .green: String(localized: "Green", table: "Editor")
        case .teal: String(localized: "Teal", table: "Editor")
        case .pink: String(localized: "Pink", table: "Editor")
        case .custom: rawValue
        case .purple: String(localized: "Purple", table: "Editor")
        case .blue: String(localized: "Blue", table: "Editor")
        case .white: String(localized: "White", table: "Editor")
        case .black: String(localized: "Black", table: "Editor")
        }
    }
}
