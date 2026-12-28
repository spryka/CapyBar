import Foundation

/// Where CapyBar runs from, and whether that copy can hide icons.
///
/// One copy owns the "Allow in the Menu Bar" switches and CapyBar's record of them. Of two
/// installed copies it is the one LaunchServices resolves for the bundle ID: the other
/// would share the settings and fight it. The folder is the user's choice (Homebrew's
/// `--appdir`, ~/Applications), as long as the copy stays there: one in Downloads or in the
/// Trash is soon deleted, and a translocated one has a new path at every launch, which
/// breaks its login item and Uninstall.
package enum InstallLocation {

    /// Where a download moves. Always the same name, so one renamed "CapyBar 2.app"
    /// replaces the installed copy instead of landing next to it.
    package static let installedPath = "/Applications/CapyBar.app"

    /// The user's own folders, passed in so tests don't depend on who runs them.
    package struct Folders: Sendable {
        let home: String
        let downloads: String

        package init(home: String, downloads: String) {
            self.home = home
            self.downloads = downloads
        }

        package static var current: Folders {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let downloads =
                FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? home.appendingPathComponent("Downloads")
            return Folders(
                home: AppIdentity.canonicalPath(home), downloads: AppIdentity.canonicalPath(downloads))
        }

        var personalInstalledPath: String { home + "/Applications/CapyBar.app" }
    }

    package enum Problem: Equatable, Sendable {
        /// Runs from a place it won't stay in: Downloads, the Trash, or the read-only copy
        /// Gatekeeper makes of a downloaded app (App Translocation).
        case notInstalled
        /// Installed, but LaunchServices resolves the bundle ID to another installed copy
        /// (its path), or to none.
        case otherCopy(String?)
    }

    /// A copy that can't hide doesn't count as another one: LaunchServices may
    /// prefer a newer download over the installed copy.
    /// Paths are compared as given: the caller standardizes them and resolves symlinks.
    package static func problem(bundlePath: String, resolvedPath: String?, folders: Folders) -> Problem? {
        guard isInstalled(bundlePath, folders: folders) else { return .notInstalled }
        guard let resolvedPath else { return .otherCopy(nil) }
        if trimmed(resolvedPath) == trimmed(bundlePath) || !isInstalled(resolvedPath, folders: folders) {
            return nil
        }
        return .otherCopy(resolvedPath)
    }

    /// In a folder the app stays in.
    package static func isInstalled(_ path: String, folders: Folders) -> Bool {
        !isTranslocated(path) && !isInTrash(path) && !path.hasPrefix(folders.downloads + "/")
    }

    private static func isInApplications(_ path: String, folders: Folders) -> Bool {
        path.hasPrefix("/Applications/") || path.hasPrefix(folders.home + "/Applications/")
    }

    /// Gatekeeper runs a quarantined app opened where it was downloaded from a random
    /// read-only folder.
    package static func isTranslocated(_ path: String) -> Bool {
        path.contains("/AppTranslocation/")
    }

    private static func isInTrash(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// Only a fresh download moves itself: one Gatekeeper translocated, or one in Downloads
    /// still flagged as downloaded. The flag alone says nothing: Homebrew leaves it on the
    /// apps it installs, in whatever folder the user chose.
    package static func shouldMoveAutomatically(
        bundlePath: String, source: String, isQuarantined: Bool, folders: Folders
    ) -> Bool {
        guard !isInTrash(source) else { return false }
        return isTranslocated(bundlePath) || (isQuarantined && source.hasPrefix(folders.downloads + "/"))
    }

    /// Keep a translocated copy in its original place if that is an Applications folder.
    /// Anywhere else it is a download, also on the Desktop: prefer the existing
    /// LaunchServices selection, then a standard location, then the remaining registered
    /// copies in LaunchServices order.
    package static func destination(
        source: String, preferredCopy: String?, registeredCopies: [String], folders: Folders,
        isExistingInstall: (String) -> Bool
    ) -> String {
        if isInApplications(source, folders: folders) { return source }
        let usual = [installedPath, folders.personalInstalledPath]
        let preferred = preferredCopy.map { [$0] } ?? []
        return (preferred + usual + registeredCopies).first {
            $0 != source && isInstalled($0, folders: folders) && isExistingInstall($0)
        } ?? installedPath
    }

    /// An installed copy is replaced only by a newer build (`CFBundleVersion`, a whole
    /// number in every release). Unreadable numbers fall back to replacing.
    package static func shouldReplace(installedBuild: String?, ownBuild: String?) -> Bool {
        guard let installed = installedBuild.flatMap({ Int($0) }), let own = ownBuild.flatMap({ Int($0) })
        else { return true }
        return own > installed
    }

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
