import XCTest
@testable import VideoGrabWeb

/// Pure validation logic only — no processes, no network, no downloads.
/// These are the guards that stop a videograb:// link from downloading a
/// private URL or revealing a file outside the downloads folder.
final class VideoGrabValidationTests: XCTestCase {

    func testRejectsNonHTTPSSchemes() {
        XCTAssertNil(VideoGrabConfig.validatedDownloadURL(URL(string: "file:///etc/passwd")!))
        XCTAssertNil(VideoGrabConfig.validatedDownloadURL(URL(string: "videograb://download?url=https://example.com")!))
        XCTAssertNil(VideoGrabConfig.validatedDownloadURL(URL(string: "ftp://example.com/video.mp4")!))
        XCTAssertNotNil(VideoGrabConfig.validatedDownloadURL(URL(string: "https://example.com/watch?v=1")!))
        XCTAssertNotNil(VideoGrabConfig.validatedDownloadURL(URL(string: "http://example.com/video")!))
    }

    func testRejectsLocalhostAndPrivateHosts() {
        for host in ["localhost", "127.0.0.1", "10.0.0.5", "172.16.0.1", "172.31.255.255",
                     "192.168.1.1", "169.254.169.254", "0.0.0.0"] {
            XCTAssertNil(VideoGrabConfig.validatedDownloadURL(URL(string: "https://\(host)/video")!),
                         "host \(host) should be rejected")
        }
        XCTAssertNotNil(VideoGrabConfig.validatedDownloadURL(URL(string: "https://www.youtube.com/watch?v=1")!))
    }

    func testRejectsEmbeddedCredentials() {
        XCTAssertNil(VideoGrabConfig.validatedDownloadURL(URL(string: "https://user:pass@example.com/video")!))
    }

    func testFormatQualityAudioValidation() {
        XCTAssertEqual(VideoGrabConfig.validatedFormat("mp4"), "mp4")
        XCTAssertEqual(VideoGrabConfig.validatedFormat("mp3"), "mp3")
        XCTAssertNil(VideoGrabConfig.validatedFormat("avi"))
        XCTAssertNil(VideoGrabConfig.validatedFormat(nil))

        XCTAssertEqual(VideoGrabConfig.validatedQuality("best"), "best")
        XCTAssertEqual(VideoGrabConfig.validatedQuality("1080"), "1080")
        XCTAssertNil(VideoGrabConfig.validatedQuality("99999"))
        XCTAssertNil(VideoGrabConfig.validatedQuality("1080; rm -rf /"))

        XCTAssertEqual(VideoGrabConfig.validatedAudio("flac"), "flac")
        XCTAssertNil(VideoGrabConfig.validatedAudio("wav"))
    }

    func testRevealIsRestrictedToDownloadsFolder() {
        let downloads = Downloader.downloadsDir
        XCTAssertTrue(VideoGrabConfig.isPathInsideDownloads(downloads + "/video.mp4"))
        XCTAssertFalse(VideoGrabConfig.isPathInsideDownloads("/etc/passwd"))
        XCTAssertFalse(VideoGrabConfig.isPathInsideDownloads(downloads + "/../.ssh/id_ed25519"))
        XCTAssertFalse(VideoGrabConfig.isPathInsideDownloads("/Users/other/Downloads/VideoGrab/video.mp4"))
    }

    func testVersionParsingAndComparison() {
        XCTAssertEqual(VideoGrabConfig.parseVersion("2025.01.01"), [2025, 1, 1])
        XCTAssertEqual(VideoGrabConfig.parseVersion("ffmpeg version 6.1.1"), [6, 1, 1])
        XCTAssertNil(VideoGrabConfig.parseVersion("no version here"))
        XCTAssertTrue(VideoGrabConfig.versionIsAtLeast([2025, 1, 1], minimum: [2024, 1, 1]))
        XCTAssertFalse(VideoGrabConfig.versionIsAtLeast([2023, 12, 31], minimum: [2024, 1, 1]))
        XCTAssertTrue(VideoGrabConfig.versionIsAtLeast([6], minimum: [5]))
    }
}
