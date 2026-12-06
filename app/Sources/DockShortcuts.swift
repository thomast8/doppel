import Foundation

enum DockShortcuts {
    private static let domain = "com.apple.dock" as CFString
    private static let key = "persistent-apps" as CFString

    static func adding(_ app: URL, name: String, bundleID: String,
                       to tiles: [[String: Any]]) -> [[String: Any]]? {
        let target = app.standardizedFileURL.resolvingSymlinksInPath().path
        let exists = tiles.contains { tile in
            guard let data = tile["tile-data"] as? [String: Any],
                  let file = data["file-data"] as? [String: Any],
                  let rawURL = file["_CFURLString"] as? String,
                  let url = URL(string: rawURL), url.isFileURL else { return false }
            return url.standardizedFileURL.resolvingSymlinksInPath().path == target
        }
        guard !exists else { return nil }

        let data: [String: Any] = [
            "bundle-identifier": bundleID,
            "file-data": ["_CFURLString": app.absoluteString, "_CFURLStringType": 15],
            "file-label": name,
            "file-type": 41,
        ]
        return tiles + [["tile-data": data, "tile-type": "file-tile"]]
    }

    static func add(_ app: URL, name: String) throws -> Bool {
        guard let bundle = Bundle(url: app), let bundleID = bundle.bundleIdentifier else {
            throw Failure.missingApp
        }
        guard CFPreferencesAppSynchronize(domain),
              let tiles = CFPreferencesCopyAppValue(key, domain) as? [[String: Any]] else {
            throw Failure.unreadableDock
        }
        guard let updated = adding(app, name: name, bundleID: bundleID, to: tiles) else { return false }

        CFPreferencesSetAppValue(key, updated as CFArray, domain)
        guard CFPreferencesAppSynchronize(domain) else { throw Failure.saveFailed }

        // Restart just this user's Dock so it reads the new pins.
        let refresh = Process()
        refresh.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        refresh.arguments = ["-TERM", "-U", String(getuid()), "-x", "Dock"]
        try refresh.run()
        refresh.waitUntilExit()
        // Exit 1 means there was no Dock process to refresh.
        guard refresh.terminationStatus == 0 || refresh.terminationStatus == 1 else {
            throw Failure.refreshFailed
        }
        return true
    }

    private enum Failure: LocalizedError {
        case missingApp, unreadableDock, saveFailed, refreshFailed

        var errorDescription: String? {
            switch self {
            case .missingApp: return "Doppel couldn’t find this instance’s app."
            case .unreadableDock: return "Doppel couldn’t read the existing Dock shortcuts."
            case .saveFailed: return "Doppel couldn’t save the Dock shortcut."
            case .refreshFailed: return "Doppel saved the shortcut, but couldn’t refresh the Dock."
            }
        }
    }
}
