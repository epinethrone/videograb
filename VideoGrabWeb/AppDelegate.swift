import Cocoa
import UserNotifications
import os.log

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
        // Warn early about missing / stale tools, instead of failing the
        // first download with a generic error.
        DispatchQueue.global(qos: .utility).async {
            let tools = Downloader.shared.checkToolVersions()
            if !tools.ok, let message = tools.message {
                os_log(.error, "VideoGrab tool check: %@", message)
                let content = UNMutableNotificationContent()
                content.title = "VideoGrab"
                content.body = message
                UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            }
        }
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
    /// activating configuration and asks Finder to activate, which the window
    /// server honors across Spaces.
    ///
    /// No AppleScript: the old version built a Finder script by interpolating
    /// the path into a string, which is an injection risk and is not needed —
    /// activateFileViewerSelecting plus an activating open does the same job.
    /// Only files inside ~/Downloads/VideoGrab are revealed.
    static func revealInFinder(_ path: String) {
        guard VideoGrabConfig.isPathInsideDownloads(path),
              FileManager.default.fileExists(atPath: path) else {
            os_log(.error, "VideoGrab refused to reveal a path outside the downloads folder")
            return
        }
        let fileURL = URL(fileURLWithPath: path)
        let folderURL = fileURL.deletingLastPathComponent()

        NSWorkspace.shared.activateFileViewerSelecting([fileURL])

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(folderURL, configuration: configuration)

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
    // videograb://cancel, opened by the extension's Cancel button.
    //
    // This scheme is unauthenticated: any app or website can open it. So the
    // app re-validates everything here — the extension handler validates too,
    // but a direct videograb:// link bypasses it entirely. Invalid requests
    // are ignored and logged, not executed.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            if comps.host == "cancel" {
                Downloader.shared.cancelCurrentDownload()
                continue
            }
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
                  let targetURL = URL(string: target),
                  let validURL = VideoGrabConfig.validatedDownloadURL(targetURL) else {
                os_log(.error, "VideoGrab rejected a download URL that is not a public http/https URL")
                continue
            }
            let format = VideoGrabConfig.validatedFormat(
                comps.queryItems?.first(where: { $0.name == "format" })?.value) ?? "mp4"
            let quality = VideoGrabConfig.validatedQuality(
                comps.queryItems?.first(where: { $0.name == "quality" })?.value) ?? "best"
            let audio = VideoGrabConfig.validatedAudio(
                comps.queryItems?.first(where: { $0.name == "audio" })?.value) ?? "mp3"
            Downloader.shared.download(validURL, format: format, quality: quality, audioFormat: audio)
        }
    }
}
