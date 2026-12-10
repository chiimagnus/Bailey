import AppKit

/// The state of the explicitly selected SSH project.
enum RemotePaneHeaderState: Equatable {
    case local
    case connecting(destination: String)
    case connected(destination: String)
    case disconnected(destination: String)
}

/// The tool's remote heading: `user@host` with a lamp while connected,
/// and plain sentences for every other state.
///
/// Hidden entirely when the session is local, so a local window looks exactly
/// as it does today.
final class RemotePaneHeaderView: NSView {
    private enum Metrics {
        static let lamp: CGFloat = 6
        static let gap: CGFloat = 5
        static let titleSize: CGFloat = 12
        static let subtitleSize: CGFloat = 10
        static let titleToSubtitle: CGFloat = 1
        /// Matches the top padding the panel headings below use, so the first
        /// line of the heading sits where a local session's first line does
        /// instead of riding up against the tab strip.
        static let topInset: CGFloat = 8
    }

    private let lamp = NSView(frame: .zero)
    private let label = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private lazy var lampWidth = lamp.widthAnchor.constraint(equalToConstant: 0)
    private lazy var lampHeight = lamp.heightAnchor.constraint(equalToConstant: Metrics.lamp)
    private lazy var labelGap = label.leadingAnchor.constraint(equalTo: lamp.trailingAnchor, constant: Metrics.gap)
    private lazy var topInset = label.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.topInset)
    private lazy var subtitleGap = subtitle.topAnchor.constraint(equalTo: label.bottomAnchor, constant: Metrics.titleToSubtitle)
    /// Hiding a view does not take it out of the layout, so the path's row is
    /// collapsed explicitly; otherwise a heading with no path still reserves
    /// one and the panel below it starts lower than it should.
    private lazy var subtitleHeight = subtitle.heightAnchor.constraint(equalToConstant: 0)

    /// The directory the remote session is in, shown under the destination the
    /// way the panel headings show their path. Hidden while it is unknown,
    /// which it is until the working-directory probe has answered once.
    var workingDirectory: String? {
        didSet {
            guard workingDirectory != oldValue else { return }
            applyWorkingDirectory()
        }
    }

    /// Matches the sidebar's font scaling, so this heading grows with the
    /// panel titles beneath it rather than staying a fixed size.
    var fontScale: CGFloat = 1 {
        didSet {
            guard fontScale != oldValue else { return }
            applyFont()
        }
    }

    private(set) var state: RemotePaneHeaderState = .local

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        lamp.translatesAutoresizingMaskIntoConstraints = false
        lamp.wantsLayer = true
        lamp.layer?.cornerCurve = .circular

        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitle.translatesAutoresizingMaskIntoConstraints = false
        subtitle.textColor = .secondaryLabelColor
        // Truncating the head keeps the leaf directory visible, which is the
        // part that changes as the session moves around.
        subtitle.lineBreakMode = .byTruncatingHead
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(lamp)
        addSubview(label)
        addSubview(subtitle)

        NSLayoutConstraint.activate([
            lamp.leadingAnchor.constraint(equalTo: leadingAnchor),
            lamp.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            lampWidth,
            lampHeight,

            labelGap,
            // NSTextField anchors refer to its alignment rect, not its full frame.
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor,
                                            constant: -label.alignmentRectInsets.right),
            topInset,

            subtitle.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor,
                                               constant: -subtitle.alignmentRectInsets.right),
            subtitleGap,
            subtitle.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        applyFont()
        apply(state: .local)
        applyWorkingDirectory()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - State

    func apply(state: RemotePaneHeaderState) {
        self.state = state
        isHidden = state == .local
        guard !isHidden else { return }

        label.stringValue = Self.title(for: state)
        label.textColor = Self.isProminent(state) ? .labelColor : .secondaryLabelColor
        setBaileyTooltip(Self.tooltip(for: state))
        setAccessibilityLabel(label.stringValue)

        // The lamp is only meaningful while connected; its width collapses
        // otherwise so the text keeps a single left edge in every state.
        let showsLamp = Self.isProminent(state)
        lamp.isHidden = !showsLamp
        lamp.layer?.backgroundColor = NSColor.systemGreen.cgColor
        lampWidth.constant = showsLamp ? Metrics.lamp * fontScale : 0
        applyWorkingDirectory()
    }

    // MARK: - Wording

    private static func title(for state: RemotePaneHeaderState) -> String {
        switch state {
        case .local:
            return ""
        case .connected(let destination):
            return destination
        case .connecting(let destination):
            return String(
                format: String(
                    localized: "Connecting to %@...", table: "Workspace",
                    comment: "Right pane header while an ssh connection is being established; %@ is user@host."
                ),
                destination
            )
        case .disconnected(let destination):
            return String(
                format: String(
                    localized: "Disconnected from %@", table: "Workspace",
                    comment: "Right pane header after an ssh connection dropped; %@ is user@host."
                ),
                destination
            )
        }
    }

    /// The full destination, which the heading itself may have truncated.
    private static func tooltip(for state: RemotePaneHeaderState) -> String? {
        switch state {
        case .local:
            return nil
        case .connected(let destination),
            .connecting(let destination),
            .disconnected(let destination):
            return destination
        }
    }

    private static func isProminent(_ state: RemotePaneHeaderState) -> Bool {
        if case .connected = state { return true }
        return false
    }

    /// Only meaningful next to a destination, so it goes away with the states
    /// that have no directory to speak of.
    private func applyWorkingDirectory() {
        let path = workingDirectory ?? ""
        subtitle.stringValue = path
        let hidden = path.isEmpty || !Self.isProminent(state)
        subtitle.isHidden = hidden
        subtitleHeight.isActive = hidden
        subtitleGap.constant = hidden ? 0 : Metrics.titleToSubtitle * fontScale
    }

    private func applyFont() {
        label.font = .systemFont(
            ofSize: Metrics.titleSize * fontScale, weight: .semibold
        )
        subtitle.font = .systemFont(ofSize: Metrics.subtitleSize * fontScale)
        let diameter = Metrics.lamp * fontScale
        lampWidth.constant = Self.isProminent(state) ? diameter : 0
        lampHeight.constant = diameter
        lamp.layer?.cornerRadius = diameter / 2
        labelGap.constant = Metrics.gap * fontScale
        topInset.constant = Metrics.topInset * fontScale
        subtitleGap.constant = subtitle.isHidden ? 0 : Metrics.titleToSubtitle * fontScale
    }
}
