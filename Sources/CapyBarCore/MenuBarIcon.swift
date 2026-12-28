/// The icon CapyBar wears in the menu bar. The raw values are stored in the settings.
package enum MenuBarIcon: String, CaseIterable, Sendable {
    case capybara, chevron, dot, ellipsis, grid

    package var name: String {
        switch self {
        case .capybara: "Capybara"
        case .chevron: "Chevron"
        case .dot: "Dot"
        case .ellipsis: "Ellipsis"
        case .grid: "Grid"
        }
    }

    /// What Space on the settings row picks: the next one, after the last the first.
    package var next: MenuBarIcon {
        let all = Self.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + 1) % all.count]
    }
}
