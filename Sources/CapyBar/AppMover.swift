import AppKit
import CapyBarCore
import Security
import os

private let logger = Log.logger("install")

/// Moves a downloaded CapyBar into place and reopens it from its new place, so that a fresh
/// download works without the user doing anything (see `InstallLocation`).
@MainActor
enum AppMover {

    enum Failure: Error {
        case otherApp
        case notWritable(folder: String)
        case failed(String)

        var message: String {
            switch self {
            case .otherApp:
                "Couldn’t install CapyBar: another app named CapyBar is already in Applications."
            case .notWritable(let folder):
                "Couldn’t install CapyBar: macOS didn’t allow it. Drag CapyBar into "
                    + "\(folder == "/Applications" ? "Applications" : folder) in Finder and open it from there."
            case .failed(let details):
                "Couldn’t install CapyBar: \(details)"
            }
        }
    }

    private static let lsregister =
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    /// Only a real app bundle can move: `swift run` starts a bare binary whose
    /// "bundle" is the build folder.
    static func canMove(bundleID: String) -> Bool {
        !bundleID.isEmpty && Bundle.main.bundleURL.pathExtension == "app"
    }

    /// A fresh download to install, or a translocated copy to reopen from its own path.
    static func shouldInstallAtLaunch(bundleID: String) -> Bool {
        guard canMove(bundleID: bundleID) else { return false }
        let running = Bundle.main.bundleURL
        let source = originalURL(of: running)
        return InstallLocation.shouldMoveAutomatically(
            bundlePath: AppIdentity.canonicalPath(running), source: AppIdentity.canonicalPath(source),
            isQuarantined: isQuarantined(source), folders: .current)
    }

    /// Installs this copy as /Applications/CapyBar.app, or over the older CapyBar it updates
    /// wherever that is, moves the download to the Trash and starts the installed copy once
    /// this process has quit. An installed copy that is as new or newer is kept and started
    /// instead.
    /// Returns nil on success: the caller must quit right away.
    static func moveAndRelaunch(bundleID: String) -> Failure? {
        guard canMove(bundleID: bundleID) else { return .failed("this copy isn’t an app bundle.") }
        let running = Bundle.main.bundleURL
        let source = originalURL(of: running)
        let folders = InstallLocation.Folders.current
        let workspace = NSWorkspace.shared
        let fm = FileManager.default
        let path = InstallLocation.destination(
            source: AppIdentity.canonicalPath(source),
            preferredCopy: workspace.urlForApplication(withBundleIdentifier: bundleID)?.path,
            registeredCopies: workspace.urlsForApplications(withBundleIdentifier: bundleID).map(\.path),
            folders: folders
        ) { path in
            let candidate = URL(fileURLWithPath: path)
            return (try? fm.destinationOfSymbolicLink(atPath: path)) == nil
                && InstallLocation.isInstalled(AppIdentity.canonicalPath(candidate), folders: folders)
                && !AppIdentity.isSameFile(source, candidate)
                && Bundle(url: candidate)?.bundleIdentifier == bundleID
        }
        let destination = URL(fileURLWithPath: path)
        let folder = destination.deletingLastPathComponent()

        if (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil {
            return .failed("\(destination.path) is a link.")
        }
        if AppIdentity.isSameFile(source, destination) {
            // Already in its place, only translocated: take the flag off, or the next
            // launch would be translocated as well.
            guard InstallLocation.isInstalled(AppIdentity.canonicalPath(destination), folders: folders) else {
                return .failed("the destination points to the download.")
            }
            guard isSameCode(as: destination) else {
                return .failed("the app changed while CapyBar was running.")
            }
            removeQuarantine(destination)
            guard !isQuarantined(destination) else { return .notWritable(folder: folder.path) }
            runLSRegister(["-u", running.path])
            LSRegisterURL(destination as CFURL, true)
            logger.info("already installed, relaunching without translocation")
            return relaunch(destination) ? nil : .failed("couldn’t reopen it. Quit it and open it again.")
        }
        let installed = fm.fileExists(atPath: destination.path) ? Bundle(url: destination) : nil
        if fm.fileExists(atPath: destination.path), installed?.bundleIdentifier != bundleID {
            return .otherApp
        }
        if let installed,
            !InstallLocation.shouldReplace(
                installedBuild: installed.infoDictionary?["CFBundleVersion"] as? String,
                ownBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
        {
            // An older or the same download opened again: never downgrade.
            logger.info("installed copy is as new or newer, switching to it")
            forget(source, running: running, keeping: destination)
            return relaunch(destination) ? nil : .failed("couldn’t open the installed copy.")
        }

        // Copy and check everything before touching the installed copy, so a failure
        // leaves it running as it was. Always the same name, so the next install removes
        // what an interrupted one left behind.
        let staged = folder.appendingPathComponent(".CapyBar-update.app")
        do {
            try? fm.removeItem(at: staged)
            try fm.copyItem(at: source, to: staged)
        } catch {
            try? fm.removeItem(at: staged)
            return failure(error, folder: folder)
        }
        // The flag goes only from bytes Gatekeeper already let run: the copy must be
        // this very code, unmodified. That also keeps the Accessibility grant, which is
        // tied to the code's signature.
        guard isSameCode(as: staged) else {
            try? fm.removeItem(at: staged)
            logger.error("staged copy differs from the running code")
            return .failed("the downloaded copy changed while CapyBar was running.")
        }
        // Copied by Finder, the bundle would lose the flag; copied here it keeps it, and
        // Gatekeeper would translocate the installed copy again.
        removeQuarantine(staged)

        // Give the old copy time to return its switches. If it needs a response to a
        // Quit alert, keep the download available so the user can try again.
        let others = otherCopies(bundleID: bundleID)
        guard quitOtherCopies(others) else {
            try? fm.removeItem(at: staged)
            return .failed("quit the other copy of CapyBar, then open the download again.")
        }
        do {
            if installed != nil {
                _ = try fm.replaceItemAt(destination, withItemAt: staged, options: .usingNewMetadataOnly)
            } else {
                try fm.moveItem(at: staged, to: destination)
            }
        } catch {
            try? fm.removeItem(at: staged)
            if !others.isEmpty, installed != nil {
                // This process has the same bundle ID: without a new instance macOS would
                // only bring it forward instead of starting the installed copy again.
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                workspace.openApplication(at: destination, configuration: configuration)
            }
            return failure(error, folder: folder)
        }

        forget(source, running: running, keeping: destination)
        LSRegisterURL(destination as CFURL, true)
        logger.info("installed at \(destination.path, privacy: .public), relaunching")
        guard relaunch(destination) else {
            return .failed("it is in place now, but couldn’t reopen. Quit it and open it from \(destination.path).")
        }
        return nil
    }

    /// Where the user's copy really is: for a translocated app, the folder it was
    /// opened from (Security's `SecTranslocateCreateOriginalPathForURL`).
    static func originalURL(of url: URL) -> URL {
        guard InstallLocation.isTranslocated(url.path) else { return url }
        typealias OriginalPath =
            @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) ->
            Unmanaged<CFURL>?
        guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
            let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL")
        else { return url }
        let originalPath = unsafeBitCast(symbol, to: OriginalPath.self)
        return originalPath(url as CFURL, nil)?.takeRetainedValue() as URL? ?? url
    }

    /// Leave one copy: unregister the download and its translocated view, then trash the
    /// download.
    private static func forget(_ source: URL, running: URL, keeping destination: URL) {
        guard !AppIdentity.isSameFile(source, destination) else { return }
        runLSRegister(["-u", source.path])
        if running != source { runLSRegister(["-u", running.path]) }
        try? FileManager.default.trashItem(at: source, resultingItemURL: nil)
    }

    private static func failure(_ error: Error, folder: URL) -> Failure {
        logger.error("move failed: \(error.localizedDescription, privacy: .public)")
        let code = (error as? CocoaError)?.code
        return code == .fileWriteNoPermission || code == .fileReadNoPermission
            ? .notWritable(folder: folder.path) : .failed(error.localizedDescription)
    }

    /// The bundle at `url` is valid and carries the same code directory hash as the
    /// running process.
    private static func isSameCode(as url: URL) -> Bool {
        var selfCode: SecCode?
        var selfStatic: SecStaticCode?
        var copy: SecStaticCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
            SecCodeCopyStaticCode(selfCode, [], &selfStatic) == errSecSuccess, let selfStatic,
            SecStaticCodeCreateWithPath(url as CFURL, [], &copy) == errSecSuccess, let copy,
            SecStaticCodeCheckValidity(copy, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
        else { return false }
        guard let own = uniqueHash(selfStatic), let other = uniqueHash(copy) else { return false }
        return own == other
    }

    private static func uniqueHash(_ code: SecStaticCode) -> Data? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
            let info = info as? [String: Any]
        else { return nil }
        return info[kSecCodeInfoUnique as String] as? Data
    }

    private static func otherCopies(bundleID: String) -> [NSRunningApplication] {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me }
    }

    private static func quitOtherCopies(_ others: [NSRunningApplication]) -> Bool {
        others.forEach { $0.terminate() }
        // Before it exits, the old copy checks that its icons came back.
        let deadline = Date().addingTimeInterval(10)
        while others.contains(where: { !$0.isTerminated }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return others.allSatisfy(\.isTerminated)
    }

    private static func isQuarantined(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    private static func removeQuarantine(_ bundle: URL) {
        removexattr(bundle.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        let items = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil)
        while let item = items?.nextObject() as? URL {
            removexattr(item.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    private static func runLSRegister(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsregister)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    /// Opens the installed copy only after this process is gone, so two copies never
    /// switch icons at once.
    private static func relaunch(_ app: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", #"while /bin/kill -0 "$0" 2>/dev/null; do /bin/sleep 0.2; done; exec /usr/bin/open "$1""#,
            String(ProcessInfo.processInfo.processIdentifier), app.path,
        ]
        return (try? process.run()) != nil
    }
}
