import AppKit
import CapyBarCore

/// Asks the user to pick one protected file in an Open panel that opens on its folder and
/// enables no other file. Picking it is what lets CapyBar open that one file: the menu bar
/// list in Control Center's container, or the Live Activity file (`ListFileAccess`).
@MainActor
enum ListFilePicker {
    /// Calls `completion` with the picked file, or nil when the user cancelled or picked
    /// something else.
    static func choose(
        _ file: URL = ControlCenterListStore.fileURL, message: String? = nil,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        let panel = NSOpenPanel()
        let delegate = OnlyThisFile(file)
        panel.delegate = delegate
        panel.directoryURL = file
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = false
        panel.message =
            message ?? "Choose \(file.lastPathComponent) to let CapyBar switch icons. Only this file is opened."
        panel.prompt = "Allow"
        NSApp.activate()
        panel.begin { response in
            // The delegate is held until the panel is done with it.
            withExtendedLifetime(delegate) {}
            guard response == .OK, let url = panel.url, ListFileAccess.isListFile(url, listFile: file)
            else {
                completion(nil)
                return
            }
            completion(url)
        }
    }
}

/// Enables only the one file in an Open panel, and the folders on the way to it.
private final class OnlyThisFile: NSObject, NSOpenSavePanelDelegate {
    private let path: String

    init(_ url: URL) {
        path = url.standardizedFileURL.path
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        let candidate = url.standardizedFileURL.path
        return candidate == path || path.hasPrefix(candidate + "/")
    }
}
