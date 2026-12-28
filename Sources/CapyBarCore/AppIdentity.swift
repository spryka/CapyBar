import AppKit
import Darwin

/// Which copy of an app, and which process, a bundle ID stands for. CapyBar keeps
/// checking that a pid or a bundle on disk is still the one it means.
package enum AppIdentity {
    /// The pid still belongs to `bundleID` (pids get reused).
    package static func isRunning(_ bundleID: String, pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundleID
    }

    /// The bundle's path with `..`, `.` and symbolic links resolved, so two spellings of
    /// one copy compare equal.
    package static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Also handles different spellings on a case-insensitive volume.
    package static func isSameFile(_ first: URL, _ second: URL) -> Bool {
        if canonicalPath(first) == canonicalPath(second) { return true }
        var firstInfo = stat()
        var secondInfo = stat()
        return stat(first.path, &firstInfo) == 0 && stat(second.path, &secondInfo) == 0
            && firstInfo.st_dev == secondInfo.st_dev && firstInfo.st_ino == secondInfo.st_ino
    }
}
