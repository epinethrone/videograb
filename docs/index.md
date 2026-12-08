---
title: VideoGrab - Safari video downloader for Mac
description: Download videos as MP4 or audio as MP3 straight from Safari on your Mac. One click in the toolbar, powered by yt-dlp. Works with YouTube, Vimeo, X, Twitch and hundreds of other sites.
---

# VideoGrab

Download videos and audio straight from Safari on your Mac. One click on the
toolbar icon saves the current page's video as an MP4 or its audio as an MP3.

![VideoGrab toolbar popup](screenshot.png)

- One-click MP4 video or MP3 audio download from any page
- Powered by [yt-dlp](https://github.com/yt-dlp/yt-dlp): YouTube, Vimeo, X/Twitter, Twitch and hundreds of other sites
- Best quality picked automatically, merged into a single playable MP4 (H.264 + AAC)
- Recent downloads listed in the popup
- Downloads land in `~/Downloads/VideoGrab`
- Fully local and private: no accounts, no analytics, no servers of our own
  (see Privacy in the README — the HLS fallback fetches the page itself,
  same-host only)

## Get it

Source, build instructions and FAQ: <https://github.com/epinethrone/videograb>

Requires macOS, Safari, Xcode and a free Apple ID. Safari only loads
Apple-signed extensions, so the app is built and signed on your own Mac in a
few minutes (see the README).

MIT licensed.
