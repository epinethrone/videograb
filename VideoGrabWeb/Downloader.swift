import Cocoa
import UserNotifications
import os.log

/// Single source of truth for bundle IDs, limits and tool requirements.
/// The extension bundle ID used to be hardcoded in several places; change it
/// here and in the Xcode project (PRODUCT_BUNDLE_IDENTIFIER) only.
enum VideoGrabConfig {
    static let appBundleID = "com.epinethrone.videograb"
    static let extensionBundleID = "com.epinethrone.videograb.Extension"

    /// Hard cap passed to yt-dlp (--max-filesize). A 4 GiB cap keeps a single
    /// download from filling the disk; raise it deliberately if you need
    /// longer / higher-bitrate videos, and keep the free-space check below.
    static let maxFileSize = "4G"
    static let maxFileSizeBytes: Int64 = 4 * 1024 * 1024 * 1024
    /// Refuse to start unless at least this much free space is available.
    static let minimumFreeSpaceBytes: Int64 = 2 * 1024 * 1024 * 1024

    static let downloadTimeout: TimeInterval = 30 * 60
    static let transcodeTimeout: TimeInterval = 10 * 60
    static let toolCheckTimeout: TimeInterval = 5

    /// Oldest yt-dlp / FFmpeg we will run. yt-dlp changes fast and YouTube
    /// regularly breaks older versions; running an ancient binary silently
    /// is worse than telling the user to update it.
    static let minimumYtDlpVersion = "2024.01.01"
    static let minimumFFmpegMajor = 5

    static let maxLogBytes: Int64 = 5 * 1024 * 1024
    static let historyLimit = 8

    // MARK: - download-request validation

    /// Only public http/https URLs. Rejects file:, custom schemes, URLs with
    /// embedded credentials, and localhost / private / link-local hosts, so a
    /// videograb:// link cannot be used to probe the local network (SSRF).
    /// http is allowed, not just https: the popup already accepts http pages
    /// and some legacy sites yt-dlp supports are http-only.
    static func validatedDownloadURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        guard let host = url.host, !host.isEmpty else { return nil }
        guard url.user == nil, url.password == nil else { return nil }
        guard isPublicHost(host) else { return nil }
        return url
    }

    static func isPublicHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower == "localhost.localdomain" { return false }
        if lower == "::1" || lower == "[::1]" { return false }
        if lower.hasSuffix(".local") || lower.hasSuffix(".localhost") { return false }
        // IPv4: reject loopback, private, link-local, unspecified, multicast.
        let parts = lower.split(separator: ".")
        if parts.count == 4, let first = Int(parts[0]), parts.allSatisfy({ Int($0) != nil }) {
            if first == 0 || first == 10 || first == 127 { return false }
            if first == 169, parts.count > 1, Int(parts[1]) == 254 { return false }
            if first == 172, let second = Int(parts[1]), (16...31).contains(second) { return false }
            if first == 192, let second = Int(parts[1]), second == 168 { return false }
            if first >= 224 { return false }
            return true
        }
        // IPv6: reject loopback, unspecified, link-local, unique-local.
        if lower.contains(":") {
            if lower == "::" || lower.hasPrefix("fe8") || lower.hasPrefix("fe9")
                || lower.hasPrefix("fea") || lower.hasPrefix("feb")
                || lower.hasPrefix("fc") || lower.hasPrefix("fd") { return false }
        }
        return true
    }

    static func validatedFormat(_ value: String?) -> String? {
        guard let value, value == "mp4" || value == "mp3" else { return nil }
        return value
    }

    static func validatedQuality(_ value: String?) -> String? {
        guard let value else { return nil }
        if value == "best" { return value }
        guard let height = Int(value), (144...4320).contains(height) else { return nil }
        return String(height)
    }

    static func validatedAudio(_ value: String?) -> String? {
        guard let value, ["mp3", "m4a", "flac"].contains(value) else { return nil }
        return value
    }

    /// True only if the standardized path is inside the downloads folder.
    static func isPathInsideDownloads(_ path: String) -> Bool {
        let downloads = (Downloader.downloadsDir as NSString).standardizingPath
        let candidate = (path as NSString).standardizingPath
        return candidate == downloads || candidate.hasPrefix(downloads + "/")
    }

    // MARK: - version parsing

    /// First dotted numeric version in the string, e.g. "2025.01.01" or "6.1".
    static func parseVersion(_ text: String) -> [Int]? {
        guard let range = text.range(of: #"\d+(\.\d+)*"#, options: .regularExpression) else { return nil }
        let parts = text[range].split(separator: ".").compactMap { Int($0) }
        return parts.isEmpty ? nil : parts
    }

    static func versionIsAtLeast(_ version: [Int], minimum: [Int]) -> Bool {
        for index in 0..<max(version.count, minimum.count) {
            let lhs = index < version.count ? version[index] : 0
            let rhs = index < minimum.count ? minimum[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return true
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
            .appendingPathComponent("Library/Containers/\(VideoGrabConfig.extensionBundleID)/Data/Library/Application Support/VideoGrab").path
    }
    static var statePath: String { stateDir + "/state.json" }
    static var historyPath: String { stateDir + "/history.json" }

    // One download at a time. A second request is queued, not run in parallel:
    // parallel runs used to share state.json, history.json, last-run.log and
    // the "newest file in the folder" heuristic, and could pick up / delete
    // each other's files.
    private let queueLock = NSLock()
    private var pending: [(url: URL, format: String, quality: String, audioFormat: String)] = []
    private var isRunning = false

    private let processLock = NSLock()
    private var currentProcess: Process?
    private var cancelRequested = false

    // MARK: - atomic, logged state / history

    private static func ensureStateDir() -> Bool {
        do {
            try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
            return true
        } catch {
            os_log(.error, "VideoGrab could not create state directory: %@", error.localizedDescription)
            return false
        }
    }

    /// Atomic write (Data.write with .atomic writes to a temp file and moves
    /// it into place) so a crash mid-write cannot leave a half-written
    /// state.json / history.json. Returns false and logs on failure instead
    /// of silently swallowing it with try?.
    @discardableResult
    private static func atomicWriteJSON(_ object: Any, to path: String) -> Bool {
        guard ensureStateDir() else { return false }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted]) else {
            os_log(.error, "VideoGrab could not encode JSON for %@", path)
            return false
        }
        do {
            try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
            return true
        } catch {
            os_log(.error, "VideoGrab could not write %@: %@", path, error.localizedDescription)
            return false
        }
    }

    private func writeState(_ state: [String: Any]) {
        if !Self.atomicWriteJSON(state, to: Downloader.statePath) {
            os_log(.error, "VideoGrab state was not saved; the popup may show a stale status")
        }
    }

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
        entries = Array(entries.prefix(VideoGrabConfig.historyLimit))
        if !Self.atomicWriteJSON(entries, to: Downloader.historyPath) {
            os_log(.error, "VideoGrab history was not saved")
        }
    }

    // MARK: - tool versions

    private func runToolSync(_ path: String, args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            os_log(.error, "VideoGrab could not run %@: %@", path, error.localizedDescription)
            return nil
        }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + VideoGrabConfig.toolCheckTimeout, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    /// Returns (ok, message). Called on a background queue before a download
    /// and once at launch; a missing or too-old binary is reported to the
    /// user instead of silently running it.
    func checkToolVersions() -> (ok: Bool, message: String?) {
        guard let ytDlpPath else {
            return (false, "yt-dlp was not found. Install it, then try again.")
        }
        guard let ffmpegDirectory else {
            return (false, "FFmpeg was not found. Install it to create MP3 and merged MP4 files.")
        }
        guard let ytOutput = runToolSync(ytDlpPath, args: ["--version"]),
              let ytVersion = VideoGrabConfig.parseVersion(ytOutput),
              let minimum = VideoGrabConfig.parseVersion(VideoGrabConfig.minimumYtDlpVersion),
              VideoGrabConfig.versionIsAtLeast(ytVersion, minimum: minimum) else {
            return (false, "yt-dlp is too old or could not be checked. Update it with brew upgrade yt-dlp, then try again.")
        }
        let ffmpeg = ffmpegDirectory + "/ffmpeg"
        guard let ffOutput = runToolSync(ffmpeg, args: ["-version"]),
              let ffVersion = VideoGrabConfig.parseVersion(ffOutput),
              !ffVersion.isEmpty, ffVersion[0] >= VideoGrabConfig.minimumFFmpegMajor else {
            return (false, "FFmpeg is too old or could not be checked. Update it with brew upgrade ffmpeg, then try again.")
        }
        return (true, nil)
    }

    static func freeDiskSpaceBytes(at path: String) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
              let free = attrs[.systemFreeSize] as? NSNumber else { return nil }
        return free.int64Value
    }

    // MARK: - queue / cancel

    func download(_ url: URL, format: String = "mp4", quality: String = "best", audioFormat: String = "mp3") {
        // Defence in depth: the app re-validates everything the extension
        // already validated, because videograb:// can be opened directly.
        guard let validURL = VideoGrabConfig.validatedDownloadURL(url),
              let validFormat = VideoGrabConfig.validatedFormat(format),
              let validQuality = VideoGrabConfig.validatedQuality(quality),
              let validAudio = VideoGrabConfig.validatedAudio(audioFormat) else {
            os_log(.error, "VideoGrab rejected an invalid download request")
            return
        }
        queueLock.lock()
        pending.append((url: validURL, format: validFormat, quality: validQuality, audioFormat: validAudio))
        let shouldStart = !isRunning
        if shouldStart { isRunning = true }
        queueLock.unlock()
        if shouldStart { startNext() }
    }

    /// Terminates the running yt-dlp / FFmpeg process. The download loop
    /// notices the termination, writes a "cancelled" state and starts the
    /// next queued download (if any).
    func cancelCurrentDownload() {
        // Cancel the running download and drop anything queued behind it;
        // otherwise a queued download would start immediately afterwards.
        queueLock.lock()
        pending.removeAll()
        queueLock.unlock()
        processLock.lock()
        cancelRequested = true
        let process = currentProcess
        processLock.unlock()
        process?.terminate()
    }

    private func setCurrentProcess(_ process: Process?) {
        processLock.lock()
        currentProcess = process
        processLock.unlock()
    }

    private func isCancelled() -> Bool {
        processLock.lock()
        defer { processLock.unlock() }
        return cancelRequested
    }

    /// Runs queued downloads one at a time on a background queue.
    /// runDownload is synchronous, so the loop below really does wait for
    /// one download to finish before starting the next.
    private func startNext() {
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                self.queueLock.lock()
                guard let next = self.pending.first else {
                    self.isRunning = false
                    self.queueLock.unlock()
                    return
                }
                self.pending.removeFirst()
                self.queueLock.unlock()

                self.processLock.lock()
                self.cancelRequested = false
                self.processLock.unlock()

                self.runDownload(next.url, format: next.format, quality: next.quality,
                                 audioFormat: next.audioFormat, id: UUID().uuidString)
            }
        }
    }

    // MARK: - errors

    /// Turn yt-dlp's stderr into a sentence a person can act on. This is a
    /// fallback only: exit codes / timeout / cancel are reported first, in
    /// the caller, because yt-dlp's wording changes between versions.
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

    // MARK: - transcode

    /// Ensures an MP4 uses H.264 video (yuv420p) with AAC audio, the profile
    /// upload targets accept; transcodes with FFmpeg when the download used a
    /// different codec. Returns the (possibly replaced) file path.
    private func normalizeForUpload(_ path: String, ffmpegDirectory: String, logHandle: FileHandle?) -> String {
        guard VideoGrabConfig.isPathInsideDownloads(path) else { return path }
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
        setCurrentProcess(transcode)
        var timedOut = false
        let watchdog = DispatchWorkItem {
            if transcode.isRunning { timedOut = true; transcode.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + VideoGrabConfig.transcodeTimeout, execute: watchdog)
        transcode.waitUntilExit()
        watchdog.cancel()
        setCurrentProcess(nil)
        guard !timedOut, !isCancelled(), transcode.terminationStatus == 0,
              FileManager.default.fileExists(atPath: tmp) else {
            try? FileManager.default.removeItem(atPath: tmp)
            return path
        }
        // Replace atomically-ish: move the old file aside only after the new
        // one exists, and restore it if the final move fails.
        let backup = path + ".orig"
        do {
            try FileManager.default.moveItem(atPath: path, toPath: backup)
            do {
                try FileManager.default.moveItem(atPath: tmp, toPath: path)
                try? FileManager.default.removeItem(atPath: backup)
            } catch {
                try? FileManager.default.moveItem(atPath: backup, toPath: path)
                try? FileManager.default.removeItem(atPath: tmp)
                return path
            }
        } catch {
            try? FileManager.default.removeItem(atPath: tmp)
            return path
        }
        return path
    }

    /// The file a single yt-dlp pass produced, inside its own work folder.
    /// The old code picked the newest .mp4 in the whole downloads folder by
    /// modification time, which could pick up another download's (or the
    /// user's own) file. This is scoped to one isolated work folder, and the
    /// result is verified to be inside the downloads folder before use.
    private func resultFile(in workDir: String, audioOnly: Bool, audioExt: String, before: Set<String>) -> String? {
        let ext = audioOnly ? audioExt : "mp4"
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: workDir) else { return nil }
        let candidates = items
            .filter { $0.hasSuffix(".\(ext)") && !before.contains($0) }
            .compactMap { name -> (String, Date)? in
                let path = workDir + "/" + name
                guard VideoGrabConfig.isPathInsideDownloads(path),
                      let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let date = attrs[.modificationDate] as? Date else { return nil }
                return (path, date)
            }
            .sorted { $0.1 > $1.1 }
        return candidates.first?.0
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

    /// Caps redirects to the same host. URLSession follows redirects by
    /// default, with no limit, which could send the request elsewhere.
    private final class SameHostRedirectDelegate: NSObject, URLSessionTaskDelegate {
        let allowedHost: String
        var redirectCount = 0
        init(allowedHost: String) { self.allowedHost = allowedHost }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard redirectCount < 5, request.url?.host == allowedHost else {
                completionHandler(nil)
                return
            }
            redirectCount += 1
            completionHandler(request)
        }
    }

    /// Some sites serve stream URLs that yt-dlp cannot decode, but the video
    /// page still embeds a signed HLS master manifest as a link tag. When the
    /// direct extraction fails we read the page ourselves and return that
    /// manifest plus the page title, so yt-dlp's generic extractor can retry
    /// against the manifest URL instead of the page.
    ///
    /// Async (no semaphore block) and same-host only: only a <link> tag whose
    /// manifest URL is on the same host as the page is accepted. The old code
    /// also accepted any https://….m3u8 string anywhere in the HTML, which
    /// could be an unrelated / attacker-controlled manifest.
    private static func embeddedManifestSource(for pageURL: URL,
                                               completion: @escaping ((manifest: String, title: String)?) -> Void) {
        guard let pageHost = pageURL.host else { completion(nil); return }
        var request = URLRequest(url: pageURL, timeoutInterval: 20)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        let delegate = SameHostRedirectDelegate(allowedHost: pageHost)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        session.dataTask(with: request) { data, _, _ in
            defer { session.finishTasksAndInvalidate() }
            guard let data,
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                  let manifestString = firstCapture(#"<link[^>]+href=\"(https://[^\"]+\.m3u8)\"[^>]*>"#, in: html),
                  let manifestURL = URL(string: manifestString),
                  manifestURL.host == pageHost else {
                completion(nil)
                return
            }
            let rawTitle = firstCapture(#"<meta[^>]*property=\"og:title\"[^>]*content=\"([^\"]*)\""#, in: html)
                ?? firstCapture("<title>([^<]*)</title>", in: html)
                ?? "video"
            var result = (manifest: manifestString, title: htmlUnescape(rawTitle))
            // Prefer an H.264 variant of the manifest when the site offers one:
            // AV1/HEVC files are rejected by some upload targets.
            if result.manifest.contains(".av1.mp4.m3u8") {
                let candidate = result.manifest.replacingOccurrences(of: ".av1.mp4.m3u8", with: ".h264.mp4.m3u8")
                urlReachable(candidate) { reachable in
                    if reachable { result.manifest = candidate }
                    completion(result)
                }
                return
            }
            completion(result)
        }.resume()
    }

    /// Quick reachability check for a manifest variant URL (Range probe).
    /// Async; the old semaphore version blocked a thread for up to 12s.
    private static func urlReachable(_ urlString: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: urlString), url.scheme == "https" else { completion(false); return }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request) { _, response, _ in
            defer { session.finishTasksAndInvalidate() }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            completion(status == 200 || status == 206)
        }.resume()
    }

    // MARK: - download

    private func rotateLog(at logPath: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logPath),
              let size = attrs[.size] as? NSNumber, size.int64Value > VideoGrabConfig.maxLogBytes else { return }
        let backup = logPath + ".1"
        try? FileManager.default.removeItem(atPath: backup)
        try? FileManager.default.moveItem(atPath: logPath, toPath: backup)
    }

    private func runDownload(_ url: URL, format: String, quality: String, audioFormat: String, id: String) {
        let dir = Downloader.downloadsDir
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            os_log(.error, "VideoGrab could not create downloads folder: %@", error.localizedDescription)
        }
        let audioOnly = (format == "mp3")
        let audioExt: String = (audioFormat == "m4a" || audioFormat == "flac") ? audioFormat : "mp3"
        // Notification bodies no longer include the full URL (it could be
        // long, and could leak a signed / private link onto the lock screen).
        notify("VideoGrab", audioOnly ? "Audio download started." : "Video download started.")
        writeState([
            "id": id, "format": format, "url": url.absoluteString,
            "status": "downloading", "progress": 0, "file": NSNull(), "error": NSNull(),
        ])

        // Synchronous: startNext() already runs this on a background queue,
        // so the queue really does wait for one download to finish.
        do {
            // Tool versions first: missing / too-old binaries are reported
            // instead of silently running them.
            let tools = self.checkToolVersions()
            guard tools.ok else {
                let message = tools.message ?? "yt-dlp or FFmpeg is unavailable."
                self.writeState(["id": id, "format": format, "status": "error",
                                 "error": message, "progress": NSNull(), "file": NSNull()])
                self.notify("VideoGrab", message)
                return
            }
            guard let ytDlpPath = self.ytDlpPath, let ffmpegDirectory = self.ffmpegDirectory else {
                self.writeState(["id": id, "format": format, "status": "error",
                                 "error": "yt-dlp or FFmpeg was not found. Install them, then try again.",
                                 "progress": NSNull(), "file": NSNull()])
                return
            }
            // Free-space check before any bytes are downloaded.
            if let free = Downloader.freeDiskSpaceBytes(at: dir), free < VideoGrabConfig.minimumFreeSpaceBytes {
                let message = "Not enough free disk space to download. Free at least 2 GB, then try again."
                self.writeState(["id": id, "format": format, "status": "error",
                                 "error": message, "progress": NSNull(), "file": NSNull()])
                self.notify("VideoGrab", message)
                return
            }

            // Per-download work folder: yt-dlp writes here, and only here,
            // so one download cannot pick up another download's files. The
            // finished file is moved to ~/Downloads/VideoGrab at the end.
            let workDir = dir + "/.work-" + id
            do {
                try FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
            } catch {
                os_log(.error, "VideoGrab could not create work folder: %@", error.localizedDescription)
            }
            defer { try? FileManager.default.removeItem(atPath: workDir) }

            let logPath = dir + "/last-run.log"
            self.rotateLog(at: logPath)
            FileManager.default.createFile(atPath: logPath, contents: nil)
            var logHandle = FileHandle(forWritingAtPath: logPath)

            // One yt-dlp pass against a target (page URL or manifest URL).
            // Returns whether it succeeded, the captured output tail, and the
            // file it produced (tracked in its own work folder, not guessed
            // from the newest file in the downloads folder).
            let attempt: (String, String?, Bool) -> (ok: Bool, tail: String, file: String?, timedOut: Bool) = { target, fixedTitle, isHLS in
                let before = Set((try? FileManager.default.contentsOfDirectory(atPath: workDir)) ?? [])
                let process = Process()
                process.executableURL = URL(fileURLWithPath: ytDlpPath)
                let outputTemplate: String
                if let fixedTitle {
                    outputTemplate = workDir + "/" + Downloader.sanitizeFilename(fixedTitle) + ".%(ext)s"
                } else {
                    // Name the file "Title.ext": no "[videoId]" suffix, no merge id.
                    // --restrict-filenames keeps titles from producing path
                    // traversal / control characters in the filename.
                    outputTemplate = "%(title)s.%(ext)s"
                }
                var arguments = [
                    "-P", "home:\(workDir)", "-P", "temp:\(workDir)/.tmp",
                    "-o", outputTemplate,
                    // --newline + --progress: progress lines even though stdout is a pipe.
                    "--no-playlist", "--newline", "--progress",
                    "--restrict-filenames",
                    "--max-filesize", VideoGrabConfig.maxFileSize,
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
                    self.setCurrentProcess(process)
                    var timedOut = false
                    let watchdog = DispatchWorkItem {
                        if process.isRunning { timedOut = true; process.terminate() }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + VideoGrabConfig.downloadTimeout, execute: watchdog)
                    process.waitUntilExit()
                    watchdog.cancel()
                    self.setCurrentProcess(nil)
                    outputPipe.fileHandleForReading.readabilityHandler = nil
                    if self.isCancelled() {
                        return (false, "Download cancelled.", nil, false)
                    }
                    if timedOut {
                        return (false, "The download timed out. Try again.", nil, true)
                    }
                    if process.terminationStatus == 0 {
                        // Move the produced file out of the work folder into
                        // the downloads folder, verifying it stays inside it.
                        // If the move fails, the file is left in the work
                        // folder and discarded by the defer cleanup, so we
                        // only ever report a file that is in the downloads dir.
                        var finalFile: String?
                        if let workPath = self.resultFile(in: workDir, audioOnly: audioOnly, audioExt: audioExt, before: before) {
                            var destination = dir + "/" + (workPath as NSString).lastPathComponent
                            if VideoGrabConfig.isPathInsideDownloads(destination) {
                                if FileManager.default.fileExists(atPath: destination) {
                                    // Name collision: keep both files.
                                    let base = (destination as NSString).deletingPathExtension
                                    let ext = (destination as NSString).pathExtension
                                    var n = 1
                                    while FileManager.default.fileExists(atPath: destination) {
                                        n += 1
                                        destination = "\(base) (\(n)).\(ext)"
                                    }
                                }
                                do {
                                    try FileManager.default.moveItem(atPath: workPath, toPath: destination)
                                    if FileManager.default.fileExists(atPath: destination) {
                                        finalFile = destination
                                    }
                                } catch {
                                    os_log(.error, "VideoGrab could not move the finished file: %@", error.localizedDescription)
                                }
                            }
                        }
                        var file = finalFile
                        if let f = file, !audioOnly {
                            file = self.normalizeForUpload(f, ffmpegDirectory: ffmpegDirectory, logHandle: logHandle)
                        }
                        if let file { self.appendHistory(file: file, format: format, quality: quality, audioFormat: audioExt) }
                        self.writeState(["id": id, "format": format, "url": url.absoluteString,
                                         "status": "done", "progress": 100,
                                         "file": file ?? NSNull(), "error": NSNull()])
                        self.notify("VideoGrab", "Download finished.")
                        return (true, "", file, false)
                    }
                    tailLock.lock()
                    let tail = tailBuffer
                    tailLock.unlock()
                    if process.terminationStatus != 0 && tail.isEmpty {
                        return (false, "yt-dlp exited with code \(process.terminationStatus). Open the log for details.", nil, false)
                    }
                    return (false, tail, nil, false)
                } catch {
                    return (false, "Could not start yt-dlp: \(error.localizedDescription)", nil, false)
                }
            }

            // First pass: let yt-dlp extract the page itself.
            let first = attempt(url.absoluteString, nil, false)
            if first.ok { return }
            if self.isCancelled() {
                self.writeState(["id": id, "format": format, "status": "error",
                                 "error": "Download cancelled.", "progress": NSNull(), "file": NSNull()])
                self.notify("VideoGrab", "Download cancelled.")
                return
            }

            // Fallback: when the page embeds a signed HLS master manifest,
            // retry against the manifest with yt-dlp's generic extractor.
            // Async now: the old version blocked this thread on a semaphore.
            let group = DispatchGroup()
            group.enter()
            var fallbackResult: (ok: Bool, tail: String)?
            Downloader.embeddedManifestSource(for: url) { source in
                defer { group.leave() }
                guard let source else { return }
                let second = attempt(source.manifest, source.title, true)
                if second.ok {
                    fallbackResult = (true, "")
                } else {
                    fallbackResult = (false, second.tail)
                }
            }
            group.wait()
            if let fallbackResult, fallbackResult.ok { return }
            if self.isCancelled() {
                self.writeState(["id": id, "format": format, "status": "error",
                                 "error": "Download cancelled.", "progress": NSNull(), "file": NSNull()])
                self.notify("VideoGrab", "Download cancelled.")
                return
            }

            // Exit-code / timeout / cancel first; log-substring classification
            // is only the fallback for a plain yt-dlp failure.
            let message: String
            if first.timedOut || first.tail.hasPrefix("The download timed out") {
                message = "The download timed out. Try again."
            } else if first.tail.hasPrefix("Could not start") || first.tail.hasPrefix("yt-dlp exited") {
                message = first.tail
            } else {
                message = self.classifyError(first.tail)
            }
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
