@testable import Bailey

extension Project {
    /// Registers and selects an already constructed tab in native fixtures.
    func append(_ tab: PaneTab) {
        register(tab)
        tabs.append(tab)
        selectTab(tab.id)
    }
}

@MainActor
extension WorkspaceApplication {
    /// Construct a registered model without creating a SwiftUI scene.
    func makeWindow() -> WorkspaceWindowModel {
        let window = WorkspaceWindowModel(application: self)
        register(window)
        return window
    }
}

@MainActor
extension PaneContent {
    var isFile: Bool {
        if case .file = self { return true }
        return false
    }
}
