/// Which running copy of CapyBar may write the ledger and the list. A copy claims them only
/// while no other runs, so at most one holds them, and it holds them until it exits.
package struct SwitchOwnership {
    package private(set) var isHeld = false

    package init() {}

    /// While another copy runs, the holder may still put its own switches back, but makes
    /// no new changes.
    package mutating func claim(otherCopyRunning: Bool, restoring: Bool) -> Bool {
        guard !otherCopyRunning || (isHeld && restoring) else { return false }
        isHeld = true
        return true
    }
}
