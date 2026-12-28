import Darwin
import Foundation

/// Keeps the ledger and list under a single writer, even if LaunchServices selects
/// a different copy before the current one can put its switches back.
@MainActor
package final class SwitchOwnership {
    package enum Acquisition: Equatable {
        case acquired
        case busy
        case failed
    }

    private let file: URL
    private var descriptor: Int32 = -1

    package init(
        file: URL = FileManager.default.temporaryDirectory.appending(path: "app.capybar.CapyBar.switches.lock")
    ) {
        self.file = file
    }

    package var isHeld: Bool { descriptor >= 0 }

    package func acquire() -> Acquisition {
        if isHeld { return .acquired }
        let opened = open(file.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard opened >= 0 else { return .failed }
        if flock(opened, LOCK_EX | LOCK_NB) != 0 {
            let busy = errno == EWOULDBLOCK
            close(opened)
            return busy ? .busy : .failed
        }
        descriptor = opened
        return .acquired
    }

    /// Also respect a running owner from an older build, which may have no lock.
    package func acquireForRestore(otherOwnerRunning: @autoclosure () -> Bool) -> Acquisition {
        if !isHeld, otherOwnerRunning() { return .busy }
        return acquire()
    }

    package func release() {
        guard isHeld else { return }
        close(descriptor)
        descriptor = -1
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }
}
