@testable import Bailey

extension Project {
    /// Registers and selects an already constructed tab in native fixtures.
    func append(_ tab: PaneTab) {
        register(tab)
        tabs.append(tab)
        selectTab(tab.id)
    }
}
