import SafariServices
import AppKit
import os.log

// Receives browser.runtime.sendNativeMessage from the extension's background
// script and hands the page URL to the containing app over the videograb://
// scheme. The download itself runs in the app, outside Safari.
class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem

        let message: Any?
        if #available(macOS 11.0, *) {
            message = request?.userInfo?[SFExtensionMessageKey]
        } else {
            message = request?.userInfo?["message"]
        }

        var reply: [String: Any] = ["ok": true]

        if let dict = message as? [String: Any] {
            let type = dict["type"] as? String ?? "download"
            if type == "cancel" {
                // Forward to the helper; it terminates the running process.
                var comps = URLComponents()
                comps.scheme = "videograb"
                comps.host = "cancel"
                if let schemeURL = comps.url {
                    NSWorkspace.shared.open(schemeURL,
                                            configuration: { let c = NSWorkspace.OpenConfiguration(); c.activates = false; return c }())
                }
            } else if type == "init" || type == "status" {
                // Sandboxed: NSHomeDirectory() is this appex's container, which is
                // the only place it can read. The helper app writes the state there.
                // "init" answers status and history in one round trip, so the
                // popover opens with a single native message.
                let statePath = NSHomeDirectory() + "/Library/Application Support/VideoGrab/state.json"
                var snapshot: [String: Any] = ["status": "idle"]
                if let data = try? Data(contentsOf: URL(fileURLWithPath: statePath)),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    // NSExtensionItem.userInfo must be property-list serializable;
                    // NSNull is not, and the app writes nulls for absent fields.
                    snapshot = obj.compactMapValues { $0 is NSNull ? nil : $0 }
                    // Age lets the popup tell a live download from a state file
                    // left behind by a finished or crashed run.
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: statePath),
                       let modified = attrs[.modificationDate] as? Date {
                        snapshot["age"] = Date().timeIntervalSince(modified)
                    }
                }
                reply = snapshot
                if type == "init" {
                    let historyPath = NSHomeDirectory() + "/Library/Application Support/VideoGrab/history.json"
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: historyPath)),
                       let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                        reply["entries"] = entries.map { $0.compactMapValues { $0 is NSNull ? nil : $0 } }
                    } else {
                        reply["entries"] = []
                    }
                }
            } else if type == "clearHistory" {
                // Forgets the list only; downloaded files stay in ~/Downloads/VideoGrab.
                // Atomic write, so a crash cannot leave a half-written file.
                let path = NSHomeDirectory() + "/Library/Application Support/VideoGrab/history.json"
                let cleared = (try? Data("[]".utf8).write(to: URL(fileURLWithPath: path), options: [.atomic])) != nil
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
            } else if let urlString = dict["url"] as? String,
                      let pageURL = URL(string: urlString),
                      let scheme = pageURL.scheme?.lowercased(),
                      (scheme == "http" || scheme == "https"),
                      let host = pageURL.host, !host.isEmpty,
                      host.lowercased() != "localhost", !host.lowercased().hasSuffix(".local"),
                      !host.hasPrefix("127."), !host.hasPrefix("10."),
                      !host.hasPrefix("192.168."), !host.hasPrefix("169.254.") {
                // Defence in depth: the helper re-validates this too, because
                // videograb:// can be opened directly, bypassing the popup.
                // Private / loopback hosts are rejected here as well.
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
