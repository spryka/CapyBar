import Darwin.membership
import Foundation
import os

private let logger = Log.logger("indicator")

/// What the system log says about the access indicator (see `IndicatorHider`).
package enum IndicatorEvent: Equatable, Sendable {
    /// The log is being read from here on.
    case ready
    /// The agent added its white icon.
    case added
    /// MenuBarAgent has the agent's icon: logged up to about 35 ms after it creates one, and
    /// again when its entry goes on or off.
    case shown
    /// The agent took its white icon away.
    case removed
    /// The blue Live Activity shows.
    case liveActivity
    /// The log stopped.
    case ended

    /// Pure. `line` is one line of `log stream`; nil for lines about anything else.
    package init?(line: String) {
        if line.hasPrefix("Filtering the log data") {
            self = .ready
        } else if line.contains("No server elements") {
            self = .shown
        } else if line.contains("Added the menu extra") {
            self = .added
        } else if line.contains("Removed the menu extra") {
            self = .removed
        } else if line.contains("Showing the Live Activity") {
            self = .liveActivity
        } else {
            return nil
        }
    }
}

@MainActor
package protocol IndicatorWatching: AnyObject {
    func start(_ onEvent: @escaping @MainActor (IndicatorEvent) -> Void)
    func stop()
}

/// `log stream`, limited to the few messages of macOS's own two processes. macOS posts
/// nothing else when the icon appears. It runs only while the user hides the indicator, and
/// ends with CapyBar: its output has nowhere to go then. Tests use a fake.
@MainActor
package final class IndicatorLogWatch: IndicatorWatching {
    nonisolated static let predicate =
        "(process == \"AXVisualSupportAgent\" AND subsystem == \"com.apple.accessibility.AXVisualSupportAgent\" "
        + "AND (category == \"DisplayInUseMenuExtra\" OR eventMessage BEGINSWITH \"Showing the Live Activity\")) OR "
        + "(process == \"MenuBarAgent\" AND subsystem == \"com.apple.menubar\" AND category == \"statusItems\" "
        + "AND eventMessage BEGINSWITH \"No server elements\" "
        + "AND eventMessage CONTAINS \"\(TrackedApplications.indicatorID)\")"

    /// Whether this user may read the system log: macOS lets only administrators.
    package static var isAllowed: Bool {
        let adminGroup: gid_t = 80
        var user = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var group = user
        var isMember: Int32 = 0
        return mbr_uid_to_uuid(getuid(), &user) == 0 && mbr_gid_to_uuid(adminGroup, &group) == 0
            && mbr_check_membership(&user, &group, &isMember) == 0 && isMember == 1
    }

    private var process: Process?
    private var reading: Task<Void, Never>?

    package init() {}

    package func start(_ onEvent: @escaping @MainActor (IndicatorEvent) -> Void) {
        stop()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "compact", "--level", "default", "--predicate", Self.predicate]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            self.process = process
        } catch {
            logger.error("couldn't read the system log: \(error.localizedDescription, privacy: .public)")
            try? output.fileHandleForWriting.close()
        }
        // `bytes` reads on a queue the whole process shares: nothing else may use it.
        reading = Task {
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    guard !Task.isCancelled else { return }
                    if let event = IndicatorEvent(line: line) { onEvent(event) }
                }
            } catch {}
            if !Task.isCancelled { onEvent(.ended) }
        }
    }

    package func stop() {
        reading?.cancel()
        reading = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }
}
