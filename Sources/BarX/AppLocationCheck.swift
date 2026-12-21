import Foundation

/// Checks whether BarX is installed in `/Applications/` and not running from App Translocation.
enum AppLocationCheck {
    static var bundlePath: String {
        Bundle.main.bundleURL.standardizedFileURL.path
    }

    static var isTranslocated: Bool {
        let path = bundlePath
        return path.contains("/AppTranslocation/") ||
            (path.hasPrefix("/private/var/folders/") && path.contains("AppTranslocation"))
    }

    static var isInApplications: Bool {
        !isTranslocated && bundlePath.hasPrefix("/Applications/")
    }

    static var statusDescription: String {
        if isTranslocated {
            return "Running from a translocated location. Move BarX.app to /Applications so macOS keeps its menu bar icon visible."
        }
        if isInApplications {
            return "Installed in /Applications."
        }
        return "Running outside /Applications (\(bundlePath)). Move BarX.app to /Applications so the allow-list never hides its own icon."
    }
}
