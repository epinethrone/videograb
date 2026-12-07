import Cocoa
import UserNotifications

@main
class AppDelegate: NSObject, NSApplicationDelegate {

    // No storyboard: wire the delegate ourselves, then run the event loop.
    static func main() {
        let app = NSApplication.shared
        app.delegate = AppDelegate()
        app.run()
    }

    // Retained so the menu bar item does not disappear.
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // This app is a background download helper (LSUIElement in Info.plist
        // keeps it out of the Dock); it lives in the menu bar instead.
        NSApp.setActivationPolicy(.accessory)
        NSApp.windows.forEach { $0.orderOut(nil) }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        installStatusItem()
    }

    /// Menu bar presence: a small download glyph with a two-item menu.
    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else { return }
        button.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "VideoGrab")
        button.toolTip = "VideoGrab"
        button.target = self
        button.action = #selector(statusItemClicked(_:))

        let menu = NSMenu()
        menu.addItem(menuItem("Open Downloads Folder", #selector(openDownloadsFolder)))
        menu.addItem(menuItem("Show Last Log", #selector(showLastLog)))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(menuItem("Quit VideoGrab", #selector(quitVideoGrab)))
        item.menu = menu
        statusItem = item
    }

    private func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        statusItem?.menu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: sender)
    }

    @objc private func openDownloadsFolder() {
        let dir = URL(fileURLWithPath: Downloader.downloadsDir)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(dir, configuration: configuration)
    }

    @objc private func showLastLog() {
        Self.revealInFinder(Downloader.downloadsDir + "/last-run.log")
    }

    @objc private func quitVideoGrab() {
        NSApp.terminate(nil)
    }

    /// Bring Finder to the front on the file, even when Safari is full screen.
    /// A background accessory app's plain activate() call is often ignored while
    /// another app owns a full-screen Space, so this opens the folder with an
    /// activating configuration and asks Finder to activate through AppleScript,
    /// which the window server honors across Spaces.
    static func revealInFinder(_ path: String) {
        let fileURL = URL(fileURLWithPath: path)
        let folderURL = fileURL.deletingLastPathComponent()

        NSWorkspace.shared.activateFileViewerSelecting([fileURL])

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(folderURL, configuration: configuration)

        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        tell application "Finder"
            activate
            reveal (POSIX file "\(escaped)")
            set frontmost to true
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)

        NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.finder")
            .first?
            .activate(options: [.activateAllWindows])
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The helper must stay alive while yt-dlp runs in the background;
        // quitting immediately after launch kills the download mid-flight.
        return false
    }

    // videograb://download?url=<page url>&format=mp4|mp3, opened by the Safari extension.
    // videograb://reveal?path=<file>, opened by the extension's "Show in Finder" button.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            if comps.host == "reveal",
               let path = comps.queryItems?.first(where: { $0.name == "path" })?.value {
                Self.revealInFinder(path)
                continue
            }
            if comps.host == "revealLog" {
                Self.revealInFinder(Downloader.downloadsDir + "/last-run.log")
                continue
            }
            guard comps.host == "download",
                  let target = comps.queryItems?.first(where: { $0.name == "url" })?.value,
                  let targetURL = URL(string: target) else { continue }
            let format = comps.queryItems?.first(where: { $0.name == "format" })?.value ?? "mp4"
            let quality = comps.queryItems?.first(where: { $0.name == "quality" })?.value ?? "best"
            let audio = comps.queryItems?.first(where: { $0.name == "audio" })?.value ?? "mp3"
            Downloader.shared.download(targetURL, format: format, quality: quality, audioFormat: audio)
        }
    }
}

final class Downloader: NSObject {
    static let shared = Downloader()
    private let ytDlpPath: String? = Downloader.firstExistingPath([
        "/opt/homebrew/bin/yt-dlp",
        "/usr/local/bin/yt-dlp",
        "/usr/bin/yt-dlp"
    ])
    private let ffmpegDirectory: String? = Downloader.firstExistingDirectory([
        "/opt/homebrew/bin",
        "/usr/local/bin"
    ], containing: ["ffmpeg", "ffprobe"])

    static var downloadsDir: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/VideoGrab").path
    }
    // The Safari extension's appex is sandboxed and cannot read ~/Downloads,
    // so the download state lives inside the appex's own container; this helper
    // app is unsandboxed and writes it there.
    static var stateDir: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.epinethrone.videograb.Extension/Data/Library/Application Support/VideoGrab").path
    }
    static var statePath: String { stateDir + "/state.json" }

    private func writeState(_ state: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted]) else { return }
        try? data.write(to: URL(fileURLWithPath: Downloader.statePath))
    }

    static var historyPath: String { stateDir + "/history.json" }

    /// Newest-first list of completed downloads (capped), read by the popup.
    private func appendHistory(file: String, format: String, quality: String, audioFormat: String) {
        var entries: [[String: Any]] = []
        if let data = try? Data(contentsOf: URL(fileURLWithPath: Downloader.historyPath)),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            entries = existing
        }
        entries.insert([
            "file": file,
            "name": (file as NSString).lastPathComponent,
            "format": format,
            "quality": quality,
            "audio": audioFormat,
            "date": ISO8601DateFormatter().string(from: Date()),
        ], at: 0)
        entries = Array(entries.prefix(8))
        if let data = try? JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: Downloader.historyPath))
        }
    }

    /// Turn yt-dlp's stderr into a sentence a person can act on.
    private func classifyError(_ log: String) -> String {
        let text = log.lowercased()
        if text.contains("unsupported url") || text.contains("no suitable infojson") || text.contains("no suitable infextractor") {
            return "This site isn't supported by yt-dlp."
        }
        if text.contains("private video") || text.contains("video unavailable") || text.contains("has been removed") || text.contains("account associated with this video has been terminated") {
            return "This video is unavailable or private."
        }
        if text.contains("members-only") || text.contains("join this channel") {
            return "This video is for channel members only."
        }
        if text.contains("sign in") || text.contains("log in") || text.contains("login required") || text.contains("cookies") {
            return "This page needs a sign-in, which VideoGrab doesn't support yet."
        }
        if text.contains("geo") && text.contains("block") {
            return "This video is blocked in your region."
        }
        if text.contains("http error 404") || text.contains("not found") {
            return "The video could not be found (404)."
        }
        if text.contains("http error 403") {
            return "The site refused the download (403)."
        }
        if text.contains("requested format is not available") {
            return "That quality isn't available for this video. Try Best."
        }
        if text.contains("no video formats found") {
            return "No downloadable video found. The site may require a sign-in, which VideoGrab doesn't support."
        }
        if text.contains("ffmpeg") && text.contains("not found") {
            return "FFmpeg is missing, so the file could not be finished."
        }
        if text.contains("timed out") || text.contains("timeout") {
            return "The download timed out. Try again."
        }
        return "Download failed. Open the log for details."
    }

    /// Ensures an MP4 uses H.264 video (yuv420p) with AAC audio, the profile
    /// upload targets accept; transcodes with FFmpeg when the download used a
    /// different codec. Returns the (possibly replaced) file path.
    private func normalizeForUpload(_ path: String, ffmpegDirectory: String, logHandle: FileHandle?) -> String {
        let ffprobe = ffmpegDirectory + "/ffprobe"
        let ffmpeg = ffmpegDirectory + "/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffprobe),
              FileManager.default.isExecutableFile(atPath: ffmpeg) else { return path }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: ffprobe)
        probe.arguments = ["-v", "error", "-select_streams", "v:0",
                           "-show_entries", "stream=codec_name,pix_fmt", "-of", "csv=p=0", path]
        let probeOut = Pipe()
        probe.standardOutput = probeOut
        probe.standardError = Pipe()
        guard (try? probe.run()) != nil else { return path }
        let probeData = probeOut.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        let info = String(data: probeData, encoding: .utf8) ?? ""
        let parts = info.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",")
        if parts.count >= 2, parts[0] == "h264", parts[1] == "yuv420p" { return path }
        // Transcode to H.264/AAC yuv420p with faststart for upload targets.
        let tmp = path + ".normalize.mp4"
        let transcode = Process()
        transcode.executableURL = URL(fileURLWithPath: ffmpeg)
        transcode.arguments = ["-y", "-i", path,
                               "-c:v", "libx264", "-preset", "veryfast", "-crf", "20",
                               "-pix_fmt", "yuv420p",
                               "-c:a", "aac", "-b:a", "160k",
                               "-movflags", "+faststart", tmp]
        if let logHandle {
            transcode.standardOutput = logHandle
            transcode.standardError = logHandle
        } else {
            let drain = Pipe()
            transcode.standardOutput = drain
            transcode.standardError = drain
            drain.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
        }
        guard (try? transcode.run()) != nil else { return path }
        transcode.waitUntilExit()
        guard transcode.terminationStatus == 0, FileManager.default.fileExists(atPath: tmp) else {
            try? FileManager.default.removeItem(atPath: tmp)
            return path
        }
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.moveItem(atPath: tmp, toPath: path)
        return path
    }

    private func newestResultFile(in dir: String, audioOnly: Bool, audioExt: String = "mp3") -> String? {
        let ext = audioOnly ? audioExt : "mp4"
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        let candidates = items.filter { $0.hasSuffix(".\(ext)") }
        return candidates
            .compactMap { name -> (String, Date)? in
                let path = dir + "/" + name
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let date = attrs[.modificationDate] as? Date else { return nil }
                return (path, date)
            }
            .sorted { $0.1 > $1.1 }
            .first?.0
    }

    // MARK: - embedded manifest fallback

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let match = regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text))
        guard let match, let range = Range(match.range(at: match.numberOfRanges > 1 ? 1 : 0), in: text) else { return nil }
        return String(text[range])
    }

    private static func htmlUnescape(_ text: String) -> String {
        var result = text
        let entities: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'",
        ]
        for (entity, char) in entities { result = result.replacingOccurrences(of: entity, with: char) }
        if let regex = try? NSRegularExpression(pattern: "&#x([0-9a-fA-F]+);") {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length)).reversed()
            for m in matches {
                if let r = Range(m.range(at: 1), in: result), let code = Int(String(result[r]), radix: 16),
                   let scalar = Unicode.Scalar(code) {
                    result = (result as NSString).replacingCharacters(in: m.range, with: String(Character(scalar)))
                }
            }
        }
        return result
    }

    private static func sanitizeFilename(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " .-_()[]'&+,!"))
        var name = String(String.UnicodeScalarView(text.unicodeScalars.filter { allowed.contains($0) }))
        name = name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if name.isEmpty { name = "video" }
        if name.count > 120 { name = String(name.prefix(120)) }
        return name
    }

    /// Some sites serve stream URLs that yt-dlp cannot decode, but the video
    /// page still embeds a signed HLS master manifest as a link tag. When the
    /// direct extraction fails we read the page ourselves and return that
    /// manifest plus the page title, so yt-dlp's generic extractor can retry
    /// against the manifest URL instead of the page.
    private static func embeddedManifestSource(for pageURL: URL) -> (manifest: String, title: String)? {
        var request = URLRequest(url: pageURL, timeoutInterval: 20)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        let semaphore = DispatchSemaphore(value: 0)
        var found: (manifest: String, title: String)?
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            guard let data,
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return }
            let manifest = firstCapture(#"<link[^>]+href=\"(https://[^\"]+\.m3u8)\"[^>]*>"#, in: html)
                ?? firstCapture(#"(https://[^\"]+\.m3u8)"#, in: html)
            guard let manifest else { return }
            let rawTitle = firstCapture(#"<meta[^>]*property=\"og:title\"[^>]*content=\"([^\"]*)\""#, in: html)
                ?? firstCapture("<title>([^<]*)</title>", in: html)
                ?? "video"
            found = (manifest, htmlUnescape(rawTitle))
        }.resume()
        _ = semaphore.wait(timeout: .now() + 25)
        guard var result = found else { return nil }
        // Prefer an H.264 variant of the manifest when the site offers one:
        // AV1/HEVC files are rejected by some upload targets.
        if result.manifest.contains(".av1.mp4.m3u8") {
            let candidate = result.manifest.replacingOccurrences(of: ".av1.mp4.m3u8", with: ".h264.mp4.m3u8")
            if Downloader.urlReachable(candidate) { result.manifest = candidate }
        }
        return result
    }

    /// Quick reachability check for a manifest variant URL (Range probe).
    private static func urlReachable(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let semaphore = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: request) { _, response, _ in
            defer { semaphore.signal() }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            ok = (status == 200 || status == 206)
        }.resume()
        _ = semaphore.wait(timeout: .now() + 12)
        return ok
    }

    func download(_ url: URL, format: String = "mp4", quality: String = "best", audioFormat: String = "mp3") {
        let dir = Downloader.downloadsDir
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let audioOnly = (format == "mp3")
        let audioExt: String = (audioFormat == "m4a" || audioFormat == "flac") ? audioFormat : "mp3"
        let id = UUID().uuidString
        notify("VideoGrab", (audioOnly ? "Audio: " : "Downloading ") + url.absoluteString)
        writeState([
            "id": id, "format": format, "url": url.absoluteString,
            "status": "downloading", "progress": 0, "file": NSNull(), "error": NSNull(),
        ])

        DispatchQueue.global(qos: .userInitiated).async {
            let logPath = dir + "/last-run.log"
            FileManager.default.createFile(atPath: logPath, contents: nil)
            guard let ytDlpPath = self.ytDlpPath else {
                self.writeState(["id": id, "format": format, "status": "error",
                                 "error": "yt-dlp was not found. Install it, then try again.",
                                 "progress": NSNull(), "file": NSNull()])
                self.notify("VideoGrab", "yt-dlp was not found. Install it, then try again.")
                return
            }
            guard let ffmpegDirectory = self.ffmpegDirectory else {
                self.writeState(["id": id, "format": format, "status": "error",
                                 "error": "FFmpeg was not found. Install it to create MP3 and merged MP4 files.",
                                 "progress": NSNull(), "file": NSNull()])
                self.notify("VideoGrab", "FFmpeg was not found. Install it to create MP3 and merged MP4 files.")
                return
            }
            var logHandle = FileHandle(forWritingAtPath: logPath)

            // One yt-dlp pass against a target (page URL or manifest URL).
            // Returns whether it succeeded, plus the captured output tail so
            // the caller can classify the failure.
            let attempt: (String, String?, Bool) -> (ok: Bool, tail: String) = { target, fixedTitle, isHLS in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: ytDlpPath)
                let outputTemplate: String
                if let fixedTitle {
                    outputTemplate = dir + "/" + Downloader.sanitizeFilename(fixedTitle) + ".%(ext)s"
                } else {
                    // Name the file "Title.ext": no "[videoId]" suffix, no merge id.
                    outputTemplate = "%(title)s.%(ext)s"
                }
                var arguments = [
                    "-P", "home:\(dir)", "-P", "temp:\(dir)/.tmp",
                    "-o", outputTemplate,
                    // --newline + --progress: progress lines even though stdout is a pipe.
                    "--no-playlist", "--newline", "--progress",
                    "--ffmpeg-location", ffmpegDirectory,
                    "--no-keep-video", "--no-write-info-json", "--no-write-thumbnail",
                    "--no-write-subs", "--no-write-auto-subs",
                ]
                if audioOnly {
                    arguments += ["-x", "--audio-format", audioExt, "--audio-quality", "0"]
                } else {
                    // Height-capped selector: same codec preference, capped at the
                    // requested quality; "best" keeps the original maximum.
                    let cap = Int(quality) ?? 0
                    let selector: String
                    if isHLS {
                        // HLS manifests carry one combined stream per quality.
                        // Portrait videos are taller than their quality number,
                        // so also try the width cap before falling back to best.
                        selector = cap > 0 ? "b[height<=\(cap)]/b[width<=\(cap)]/b" : "b"
                    } else if cap > 0 {
                        selector = "bv*[height<=\(cap)][vcodec^=avc1]+ba[acodec^=mp4a]/bv*[height<=\(cap)][ext=mp4]+ba[ext=m4a]/bv*[width<=\(cap)][vcodec^=avc1]+ba[acodec^=mp4a]/b[height<=\(cap)]/b[width<=\(cap)]/b"
                    } else {
                        selector = "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/b"
                    }
                    arguments += ["-f", selector, "--merge-output-format", "mp4"]
                }
                arguments.append(target)
                process.arguments = arguments

                let outputPipe = Pipe()
                process.standardOutput = outputPipe
                process.standardError = outputPipe
                logHandle?.seekToEndOfFile()

                var lastStateWrite = Date.distantPast
                let stateQueue = DispatchQueue(label: "videograb.state")
                let tailLock = NSLock()
                var tailBuffer = ""
                outputPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    logHandle?.write(data)
                    guard let text = String(data: data, encoding: .utf8) else { return }
                    tailLock.lock()
                    tailBuffer += text
                    if tailBuffer.count > 8000 { tailBuffer = String(tailBuffer.suffix(8000)) }
                    tailLock.unlock()
                    for line in text.split(separator: "\n") {
                        // yt-dlp progress lines look like: [download]  42.3% of ~ 12.3MiB at ...
                        if line.contains("[download]") && line.contains("%"),
                           let range = line.range(of: "[0-9]+(?:\\.[0-9]+)?%", options: .regularExpression),
                           let pct = Double(line[range].dropLast()) {
                            let now = Date()
                            if now.timeIntervalSince(lastStateWrite) > 0.25 {
                                lastStateWrite = now
                                stateQueue.async {
                                    self.writeState(["id": id, "format": format, "url": url.absoluteString,
                                                     "status": "downloading", "progress": pct,
                                                     "file": NSNull(), "error": NSNull()])
                                }
                            }
                        }
                    }
                }

                do {
                    try process.run()
                    process.waitUntilExit()
                    outputPipe.fileHandleForReading.readabilityHandler = nil
                    if process.terminationStatus == 0 {
                        var file = self.newestResultFile(in: dir, audioOnly: audioOnly, audioExt: audioExt)
                        if let f = file, !audioOnly {
                            file = self.normalizeForUpload(f, ffmpegDirectory: ffmpegDirectory, logHandle: logHandle)
                        }
                        if let file { self.appendHistory(file: file, format: format, quality: quality, audioFormat: audioExt) }
                        self.writeState(["id": id, "format": format, "url": url.absoluteString,
                                         "status": "done", "progress": 100,
                                         "file": file ?? NSNull(), "error": NSNull()])
                        self.notify("VideoGrab", "Download finished.")
                        return (true, "")
                    }
                    tailLock.lock()
                    let tail = tailBuffer
                    tailLock.unlock()
                    return (false, tail)
                } catch {
                    return (false, "Could not start yt-dlp: \(error.localizedDescription)")
                }
            }

            // First pass: let yt-dlp extract the page itself.
            let first = attempt(url.absoluteString, nil, false)
            if first.ok { return }

            // Fallback: when the page embeds a signed HLS master manifest,
            // retry against the manifest with yt-dlp's generic extractor.
            if let source = Downloader.embeddedManifestSource(for: url) {
                let second = attempt(source.manifest, source.title, true)
                if second.ok { return }
            }

            let message = first.tail.hasPrefix("Could not start") ? first.tail : self.classifyError(first.tail)
            self.writeState(["id": id, "format": format, "url": url.absoluteString,
                             "status": "error", "progress": NSNull(), "file": NSNull(),
                             "error": message])
            self.notify("VideoGrab", message)
        }
    }

    private func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    private static func firstExistingPath(_ candidates: [String]) -> String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func firstExistingDirectory(_ candidates: [String], containing executables: [String]) -> String? {
        candidates.first { directory in
            executables.allSatisfy { FileManager.default.isExecutableFile(atPath: directory + "/\($0)") }
        }
    }
}
