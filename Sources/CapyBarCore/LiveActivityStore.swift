import Foundation

/// Which apps' use of Accessibility shows no blue Live Activity: what "Live Activity" under
/// System Settings › Privacy & Security › System & App Protection Override switches. The
/// I/O is behind a protocol, so tests never touch the real settings.
@MainActor
package protocol LiveActivityStore: AnyObject {
    /// Checked fresh on every call.
    var isWritable: Bool { get }
    /// The apps with a hidden Live Activity, and those that used Accessibility since the
    /// screen was last locked, as really saved; nil when that can't be read.
    func read() -> (hidden: Set<String>, recent: Set<String>)?
    /// Hides or shows the Live Activity of these apps; false unless it was really saved.
    func setHidden(_ clients: Set<String>, _ hidden: Bool) -> Bool
}

/// The real store, through the function System Settings itself uses. macOS drops the write
/// of an app that may not open the file and still reports success, so every write is read
/// back by a separate process, which doesn't share CapyBar's preferences cache.
@MainActor
package final class SystemLiveActivityStore: LiveActivityStore {
    package nonisolated static let fileURL = URL(
        fileURLWithPath: NSHomeDirectory() + "/Library/Preferences/com.apple.universalaccess.plist")
    private nonisolated static let domain = "com.apple.universalaccess"

    private typealias SetHidden = @convention(c) (CFString, Bool) -> Bool
    private static let setHiddenFunction: SetHidden? = {
        guard let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY),
            let symbol = dlsym(library, "_AXAPIUsageSetLiveActivityHiddenForClient")
        else { return nil }
        return unsafeBitCast(symbol, to: SetHidden.self)
    }()

    package init() {}

    /// macOS 27.3 brought the indicator and the function.
    package static var isSupported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)) && setHiddenFunction != nil
    }

    package var isWritable: Bool {
        let descriptor = open(Self.fileURL.path, O_RDWR)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    package func read() -> (hidden: Set<String>, recent: Set<String>)? {
        guard let domain = savedDomain(), let hidden = LiveActivityState.hiddenClients(in: domain) else { return nil }
        return (Set(hidden), LiveActivityState.recentClients(in: domain))
    }

    package func setHidden(_ clients: Set<String>, _ hidden: Bool) -> Bool {
        guard !clients.isEmpty else { return true }
        guard let function = Self.setHiddenFunction else { return false }
        for client in clients.sorted() { _ = function(client as CFString, hidden) }
        guard let saved = read()?.hidden else { return false }
        return hidden ? clients.isSubset(of: saved) : clients.isDisjoint(with: saved)
    }

    private func savedDomain() -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["export", Self.domain, "-"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        // Not `waitUntilExit`: it runs other main-queue work meanwhile. A failed export
        // doesn't parse.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

/// The format of macOS's saved state. Pure; anything unknown reads as nothing.
package enum LiveActivityState {
    /// A missing key means no app is hidden; any other shape is nil, so it is never
    /// written over.
    package static func hiddenClients(in domain: [String: Any]) -> [String]? {
        guard let value = domain["APIUsageLiveActivityHiddenClients"] else { return [] }
        return value as? [String]
    }

    package static func recentClients(in domain: [String: Any]) -> Set<String> {
        guard let data = domain["DisplayInUseState"] as? Data,
            let state = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return [] }
        let usage = (state["usage"] as? [[String: Any]] ?? []).compactMap { $0["source"] as? [String: Any] }
        let clients = (state["clients"] as? [[String: Any]] ?? []).compactMap { $0["client"] as? [String: Any] }
        return Set((usage + clients).compactMap { ($0["identityKey"] as? String).flatMap(clientID(identityKey:)) })
    }

    /// `bundle:com.example.app` and `path:/usr/local/bin/tool` without their prefix: what
    /// macOS's function takes.
    static func clientID(identityKey: String) -> String? {
        for prefix in ["bundle:", "path:"] where identityKey.hasPrefix(prefix) {
            return String(identityKey.dropFirst(prefix.count))
        }
        return nil
    }
}
