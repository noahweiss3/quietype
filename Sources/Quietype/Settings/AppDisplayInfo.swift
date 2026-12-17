import AppKit

/// An app's name and icon from its bundle ID, for showing where a dictation went.
enum AppDisplayInfo {
    static func lookup(bundleID: String) -> (name: String, icon: NSImage?) {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            var name = FileManager.default.displayName(atPath: appURL.path)
            if name.hasSuffix(".app") { name.removeLast(4) }
            return (name, NSWorkspace.shared.icon(forFile: appURL.path))
        }
        let fallback = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        return (fallback.capitalized, nil)
    }
}
