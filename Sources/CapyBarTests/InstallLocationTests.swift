import CapyBarCore
import Foundation

@MainActor
func installLocationTests() {
    let app = "/Applications/CapyBar.app"
    let translocated = "/private/var/folders/05/x/T/AppTranslocation/711A/d/CapyBar.app"
    let downloads = "/Users/me/Downloads/CapyBar.app"
    let trash = "/Users/me/.Trash/CapyBar.app"
    let volumeTrash = "/Volumes/Apps/.Trashes/501/CapyBar.app"

    let personal = "/Users/me/Applications/CapyBar.app"
    let folders = InstallLocation.Folders(home: "/Users/me", downloads: "/Users/me/Downloads")

    section("InstallLocation.problem")
    func problem(_ path: String, resolved: String?) -> InstallLocation.Problem? {
        InstallLocation.problem(bundlePath: path, resolvedPath: resolved, folders: folders)
    }
    for place in [app, personal, "/Volumes/Apps/CapyBar.app", "/Users/me/DownloadsKept/CapyBar.app"] {
        check(problem(place, resolved: place) == nil, "the resolved copy can hide from \(place)")
    }
    check(problem(app, resolved: app + "/") == nil, "a trailing slash does not make it another copy")
    check(
        problem(translocated, resolved: translocated) == .notInstalled,
        "a translocated copy cannot hide, even when LaunchServices resolves to it")
    check(
        problem("/private/var/folders/x/T/AppTranslocation/1/d/Applications/CapyBar.app", resolved: nil)
            == .notInstalled,
        "a translocated path that mentions Applications is still not installed")
    check(problem(downloads, resolved: downloads) == .notInstalled, "a copy in Downloads cannot hide")
    check(
        problem("/Users/me/Downloads/CapyBar/CapyBar.app", resolved: nil) == .notInstalled,
        "nor one in a folder inside Downloads")
    check(problem(trash, resolved: trash) == .notInstalled, "nor one in the home Trash")
    check(problem(volumeTrash, resolved: volumeTrash) == .notInstalled, "nor one in a volume's Trash")
    check(
        problem(personal, resolved: app) == .otherCopy(app),
        "with two copies, only the one LaunchServices picks can hide")
    for place in [downloads, translocated, trash, volumeTrash] {
        check(problem(app, resolved: place) == nil, "a copy that cannot hide does not stop the installed one: \(place)")
    }
    check(problem(app, resolved: nil) == .otherCopy(nil), "LaunchServices knows no copy")

    section("InstallLocation.shouldMoveAutomatically")
    func moves(_ path: String, source: String? = nil, quarantined: Bool) -> Bool {
        InstallLocation.shouldMoveAutomatically(
            bundlePath: path, source: source ?? path, isQuarantined: quarantined, folders: folders)
    }
    check(moves(translocated, source: downloads, quarantined: false), "a translocated copy reopens itself")
    check(moves(downloads, quarantined: true), "a downloaded copy moves itself")
    check(!moves(downloads, quarantined: false), "an unflagged one in Downloads waits for the button")
    check(
        !moves("/Users/me/src/CapyBar/build/CapyBar.app", quarantined: false), "a local build stays where it is")
    for place in [app, personal, "/Volumes/Apps/CapyBar.app"] {
        check(!moves(place, quarantined: true), "a copy Homebrew put in \(place) stays, flag or not")
    }
    for path in [trash, volumeTrash] {
        check(!moves(path, quarantined: true), "a quarantined app in the Trash stays there")
        check(!moves(translocated, source: path, quarantined: true), "translocation does not override the Trash")
    }

    section("InstallLocation.destination")
    func destination(
        _ source: String, preferred: String? = nil, registered: [String] = [], existing: [String] = []
    ) -> String {
        InstallLocation.destination(
            source: source, preferredCopy: preferred, registeredCopies: registered, folders: folders,
            isExistingInstall: existing.contains)
    }
    check(destination(downloads) == app, "a first download goes to /Applications")
    check(
        destination("/Users/me/Downloads/CapyBar 2.app") == app,
        "always as CapyBar.app, whatever the download is named")
    check(destination(downloads, existing: [personal]) == personal, "an update goes to ~/Applications if it is there")
    check(destination(downloads, existing: [app, personal]) == app, "/Applications first when both have one")
    check(
        destination(downloads, preferred: personal, existing: [app, personal]) == personal,
        "the LaunchServices selection takes priority")
    let custom = "/Volumes/Apps/CapyBar Work.app"
    let localBuild = "/Users/me/src/CapyBar/build/CapyBar.app"
    check(
        destination(downloads, preferred: custom, registered: [localBuild, custom], existing: [localBuild, custom])
            == custom,
        "a build found first does not displace the LaunchServices selection")
    check(
        destination(
            downloads, preferred: downloads, registered: [volumeTrash, custom], existing: [volumeTrash, custom]
        ) == custom,
        "finds a closed, renamed install after skipping the download and a stale Trash registration")
    check(
        destination(downloads, preferred: app, existing: [personal]) == personal,
        "a nonmatching bundle in /Applications does not obscure the matching personal copy")
    check(
        destination(downloads, registered: [translocated, downloads, trash]) == app,
        "a download or a leftover registration is not an update target")
    for place in [app, personal] {
        check(
            destination(place, preferred: custom, existing: [custom]) == place, "keep a translocated copy in \(place)")
    }
    let desktop = "/Users/me/Desktop/CapyBar.app"
    check(destination(desktop, preferred: desktop) == app, "a download on the Desktop goes to /Applications")
    check(
        destination(desktop, preferred: desktop, registered: [desktop, custom], existing: [desktop, custom]) == custom,
        "or updates the copy in a custom folder")

    section("InstallLocation.shouldReplace")
    check(
        InstallLocation.shouldReplace(installedBuild: "3", ownBuild: "4"),
        "a newer build replaces the installed one")
    check(!InstallLocation.shouldReplace(installedBuild: "4", ownBuild: "4"), "the same build is kept")
    check(
        !InstallLocation.shouldReplace(installedBuild: "10", ownBuild: "9"),
        "an older download never downgrades")
    check(
        InstallLocation.shouldReplace(installedBuild: nil, ownBuild: "4"),
        "an unreadable installed build is replaced")
    check(InstallLocation.shouldReplace(installedBuild: "x", ownBuild: "4"), "a non-numeric build is replaced")

    section("AppIdentity.isSameFile")
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "app.capybar.tests.\(UUID().uuidString)")
    let customFolder = root.appending(path: "Custom")
    let installed = customFolder.appending(path: "CapyBar.app")
    let alias = root.appending(path: "Applications")
    let another = root.appending(path: "CapyBar.app")
    do {
        try fm.createDirectory(at: installed, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: another, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: alias, withDestinationURL: customFolder)
        check(
            AppIdentity.isSameFile(installed, alias.appending(path: "CapyBar.app")),
            "a symlinked parent aliases the app")
        check(!AppIdentity.isSameFile(installed, another), "separate bundles are not aliases")
    } catch {
        check(false, "create app paths for the identity check: \(error)")
    }
}
