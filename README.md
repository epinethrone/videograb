# VideoGrab

Download videos and audio straight from Safari on your Mac. One click on the
toolbar icon saves the current page's video as an MP4 or its audio as an MP3,
powered by [yt-dlp](https://github.com/yt-dlp/yt-dlp) and FFmpeg. Works with
YouTube and every other site yt-dlp supports.

![License](https://img.shields.io/badge/license-MIT-blue.svg)
![Platform](https://img.shields.io/badge/platform-macOS-lightgrey.svg)
![Browser](https://img.shields.io/badge/browser-Safari-blue.svg)

VideoGrab is two things: a small macOS helper app and a Safari web extension.
The extension asks the helper for a download; the helper runs yt-dlp, shows
progress in the toolbar popup, keeps a short history of recent downloads, and
offers the finished file in Finder.

## Features

- One-click MP4 video or MP3 audio download from any page
- yt-dlp under the hood: YouTube, Vimeo, X/Twitter, Twitch, news sites and hundreds more
- Best-quality video and audio picked automatically and merged into a single playable MP4 (H.264 + AAC)
- Recent downloads listed in the popup
- Downloads land in `~/Downloads/VideoGrab`
- Fully local: no accounts, no analytics, no servers

```
VideoGrab
├── VideoGrabWeb                  macOS helper app (menu bar app)
│   ├── AppDelegate.swift         app target: yt-dlp runner, state file, notifications
│   └── ViewController.swift      web view that shows extension on/off state
└── VideoGrabWeb Extension        Safari web extension
    ├── manifest.json             Manifest V3
    ├── background.js             receives the page URL from the popup
    ├── popup.html / popup.js     MP4 / MP3 cards, quality and audio pickers
    └── SafariWebExtensionHandler.swift   appex: message to app handoff
```

Downloads land in `~/Downloads/VideoGrab`, named after the video title, and a
`last-run.log` next to them holds the full yt-dlp output for debugging.

## What it looks like

![VideoGrab toolbar popup](docs/screenshot.png)

The popup offers a one-click MP4 video download or an MP3 audio download of the
current page, and lists recent downloads below.

## Requirements

- macOS with Safari
- Xcode 16 or newer (with the Swift toolchain it builds with)
- A free Apple ID
- Homebrew

## Install

```sh
brew install yt-dlp ffmpeg
```

1. Open `VideoGrabWeb.xcodeproj` in Xcode.
2. Select your personal team in Signing & Capabilities for **both** targets,
   the app and the extension. You can change the bundle identifier if you like;
   the two targets must keep the extension ID prefixed by the app ID.
3. Product > Run to build and launch the helper.
4. Copy the built `VideoGrabWeb.app` to `/Applications`.
5. Quit and reopen Safari.
6. Enable VideoGrab in Safari Settings > Extensions.
7. Open a video page and click the VideoGrab toolbar icon, then choose MP4 or
   MP3.

Downloads land in `~/Downloads/VideoGrab`.

## Signing: this part is not optional

Safari on macOS only accepts Apple-signed web extensions. Ad-hoc, self-signed
or otherwise unsigned extensions are rejected by PlugInKit and Safari never
lists them, so there is no way to install this without signing it yourself
with a real Apple ID. That is a platform rule, not a limitation of this
project: build with your own team and Xcode will sign with your free Apple ID
for you.

If the extension does not appear, check that the app target has
`ENABLE_APP_SANDBOX = NO`. The host app spawns yt-dlp and needs to write to
`~/Downloads`; a sandboxed helper would hide the downloader behind a container
and fail silently. The extension target stays sandboxed.

## Privacy

- No analytics, no accounts, no network calls of our own.
- The only network traffic is the page URL you choose to download, sent to
  yt-dlp.
- yt-dlp and FFmpeg are the only external processes involved.
- Recent downloads are stored locally in the helper app's container.

## FAQ

### How do I download YouTube videos on a Mac?
Open the video in Safari, click the VideoGrab toolbar icon and choose MP4.
The video is saved as a playable MP4 in `~/Downloads/VideoGrab`.

### Is there a yt-dlp GUI for Mac?
VideoGrab is one: it wraps the yt-dlp command line in a Safari extension, so
there is no terminal and no config file to edit.

### Can I download only the audio as MP3?
Yes. Choose MP3 in the popup and the audio track is extracted to a high
quality MP3.

### Why do I have to build it from source instead of downloading a ready app?
Safari on macOS only loads Apple-signed extensions; ad-hoc or self-signed
builds are rejected by the system. Building in Xcode with your free Apple ID
signs it for your Mac only, which is also what keeps the extension private to
you. See "Signing" above.

### Does it work on sites other than YouTube?
Any site yt-dlp supports: Vimeo, X/Twitter, Twitch, Instagram, news sites,
and hundreds more.

### Where do the downloads go?
`~/Downloads/VideoGrab`, named after the video title.

## License

MIT. See [LICENSE](LICENSE).

## Notes for people rebuilding the project

- The bundle identifier used here is `com.epinethrone.videograb` for the app
  and `com.epinethrone.videograb.Extension` for the extension. The extension
  ID is compiled into `ViewController.swift` and `AppDelegate.swift`
  (which reads the helper state from the extension's container), so change it
  in all three places if you rename it.
- `ENABLE_APP_SANDBOX = NO` on the app target and `YES` on the extension target
  is intentional, not an oversight.
- The extension resources are referenced individually in the pbxproj
  (build phase, file reference and group). Adding a new file to the extension
  requires adding it to all of those, or it will build and then be missing
  from the app bundle.