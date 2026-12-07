import SafariServices
import AppKit
import os.log

// Receives browser.runtime.sendNativeMessage from the extension's background
// script and hands the page URL to the containing app over the videograb://
// scheme. The download itself runs in the app, outside Safari.
class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    /// Temporary diagnostics: append one line to the appex container log so the
    /// status path can be inspected without Console.app.
    static func debugLog(_ line: String) {
        let path = NSHomeDirectory() + "/Library/Application Support/VideoGrab/appex.log"
        let stamped = Date().description + " " + line + "\n"
        guard let data = stamped.data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem

        let message: Any?
        if #available(macOS 11.0, *) {
            message = request?.userInfo?[SFExtensionMessageKey]
        } else {
            message = request?.userInfo?["message"]
        }
        os_log(.default, "VideoGrab: message from extension: %@", String(describing: message))

        var reply: [String: Any] = ["ok": true]

        if let dict = message as? [String: Any] {
            let type = dict["type"] as? String ?? "download"
            if type == "status" {
                // Sandboxed: NSHomeDirectory() is this appex's container, which is
                // the only place it can read. The helper app writes the state there.
                // A Downloads fallback keeps older builds working.
                let candidates = [
                    NSHomeDirectory() + "/Library/Application Support/VideoGrab/state.json",
                    FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("Downloads/VideoGrab/state.json").path,
                ]
                var loaded = false
                for statePath in candidates {
                    guard let data = try? Data(contentsOf: URL(fileURLWithPath: statePath)),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    // NSExtensionItem.userInfo must be property-list serializable;
                    // NSNull is not, and the app writes nulls for absent fields.
                    var snapshot = obj.compactMapValues { $0 is NSNull ? nil : $0 }
                    // Age lets the popup tell a live download from a state file
                    // left behind by a finished or crashed run.
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: statePath),
                       let modified = attrs[.modificationDate] as? Date {
                        snapshot["age"] = Date().timeIntervalSince(modified)
                    }
                    reply = snapshot
                    os_log(.default, "VideoGrab: status from %{public}@ = %{public}@",
                           statePath, String(describing: reply["status"]))
                    loaded = true
                    break
                }
                if !loaded {
                    reply = ["status": "idle"]
                    os_log(.default, "VideoGrab: status idle (no readable state)")
                }
                Self.debugLog("status loaded=\(loaded) home=\(NSHomeDirectory()) reply=\(reply["status"] ?? "?")")
            } else if type == "clearHistory" {
                // Forgets the list only; downloaded files stay in ~/Downloads/VideoGrab.
                let path = NSHomeDirectory() + "/Library/Application Support/VideoGrab/history.json"
                let cleared = (try? Data("[]".utf8).write(to: URL(fileURLWithPath: path))) != nil
                reply = ["ok": cleared, "entries": []]
            } else if type == "revealLog" {
                var comps = URLComponents()
                comps.scheme = "videograb"
                comps.host = "revealLog"
                if let schemeURL = comps.url {
                    NSWorkspace.shared.open(schemeURL,
                                            configuration: { let c = NSWorkspace.OpenConfiguration(); c.activates = false; return c }())
                }
            } else if type == "history" {
                // Same container as state.json: the helper writes it, the appex reads it.
                let path = NSHomeDirectory() + "/Library/Application Support/VideoGrab/history.json"
                if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                   let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    reply = [
                        "ok": true,
                        "entries": entries.map { $0.compactMapValues { $0 is NSNull ? nil : $0 } },
                    ]
                } else {
                    reply = ["ok": true, "entries": []]
                }
            } else if type == "reveal", let path = dict["path"] as? String {
                var comps = URLComponents()
                comps.scheme = "videograb"
                comps.host = "reveal"
                comps.queryItems = [URLQueryItem(name: "path", value: path)]
                if let schemeURL = comps.url {
                    NSWorkspace.shared.open(schemeURL,
                                            configuration: { let c = NSWorkspace.OpenConfiguration(); c.activates = false; return c }())
                }
            } else if let urlString = dict["url"] as? String {
                let format = (dict["format"] as? String) == "mp3" ? "mp3" : "mp4"
                // Quality is a height cap ("best", "1080", "720" ...) for video;
                // audio is a container ("mp3", "m4a", "flac") for audio downloads.
                let rawQuality = dict["quality"] as? String ?? "best"
                let quality = Int(rawQuality).map { String($0) } ?? "best"
                let rawAudio = dict["audio"] as? String ?? "mp3"
                let audio = ["mp3", "m4a", "flac"].contains(rawAudio) ? rawAudio : "mp3"
                var comps = URLComponents()
                comps.scheme = "videograb"
                comps.host = "download"
                comps.queryItems = [
                    URLQueryItem(name: "url", value: urlString),
                    URLQueryItem(name: "format", value: format),
                    URLQueryItem(name: "quality", value: quality),
                    URLQueryItem(name: "audio", value: audio)
                ]
                if let schemeURL = comps.url {
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = false
                    NSWorkspace.shared.open(schemeURL, configuration: configuration) { _, error in
                        if let error {
                            os_log(.error, "VideoGrab could not start a download: %@", error.localizedDescription)
                        }
                    }
                }
            }
        }

        let response = NSExtensionItem()
        if #available(macOS 11.0, *) {
            response.userInfo = [SFExtensionMessageKey: reply]
        } else {
            response.userInfo = ["message": reply]
        }
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}
