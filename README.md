<div align="center">
<img src="docs/icon.png" width="112" alt="">

# Downstream

A fast download manager for macOS, with a browser extension that finds the video on the page.

[Download](https://github.com/Farhanhameeth/DownStream/releases/latest) · macOS 14 or later · Apple silicon and Intel

<img src="docs/app.png" width="820" alt="The Downstream window, showing downloads in progress with a segmented progress bar">
</div>

## Features

- **Several connections per file.** When one finishes its part, it takes over half of the largest part left, so none sit idle.
- **Pause and resume,** even after quitting, on servers that support it. Dropped connections are retried.
- **Video streams.** HLS and DASH are saved as ordinary video files, with a choice of quality and no re-encoding.
- **A Download button on videos** in Chrome, Edge, Brave, Arc and other Chromium browsers.
- **Any other file,** from the right-click menu or by letting Downstream handle all browser downloads.

## Install

1. Download the `.dmg` from [Releases](https://github.com/Farhanhameeth/DownStream/releases/latest), open it, and drag Downstream onto Applications.
2. Open Downstream. This release isn't notarized by Apple, so macOS blocks it the first time. Go to **System Settings > Privacy & Security**, scroll down, and click **Open Anyway**.
3. Follow the setup window to add the browser extension.
That's all. ffmpeg is built in, and the first time it opens, Downstream downloads [yt-dlp](https://github.com/yt-dlp/yt-dlp) and [Deno](https://deno.com) from their official GitHub releases (about 100 MB). They cover sites that use their own video format, and yt-dlp is kept up to date automatically. Ordinary downloads work straight away.

From 1.2.0 on, Downstream tells you when there's a new version and installs it for you. On an older version, download the latest one and drag it over the old app.

## Limits

- DRM-protected video isn't supported, and won't be.
- Live streams can be saved only after they end.
- There is no Safari or Firefox extension yet.

Download only what you own or have permission to save, and follow the terms of the sites you use.

## Privacy

There is no account, analytics or server. The app fetches two things for itself: the video support described above, checked against its published checksums, and a daily check of this repository for a new version, which you can turn off in Settings. The check sends nothing about you or your downloads. The app listens on `127.0.0.1:41537` and answers only its own extension. Cookies for a video's host are sent to the app so that signed-in downloads work. They go back only to that host, stay in memory, and are never saved. Private windows never share cookies.

## Build it yourself

You need Xcode. The full tests also need Node, Chrome and `brew install ffmpeg`.

```bash
scripts/build.sh                # dist/Downstream.app
scripts/dmg.sh                  # dist/Downstream-<version>.dmg
swift test                      # unit tests
scripts/e2e.sh                  # real downloads from a deliberately awkward local server
node scripts/browser-test.mjs   # the extension in a throwaway Chrome profile
scripts/update-test.sh          # a real update, and a tampered one, on a copy of the app
```

| Folder | What's in it |
| --- | --- |
| `Sources/DownstreamCore` | Download engine, HLS and DASH parsers, local server |
| `Sources/Downstream` | SwiftUI app |
| `extension` | Browser extension (Manifest V3) |
| `scripts` | Build, packaging and test tools |

To release, update `VERSION` and `CHANGELOG.md`, then push a matching tag such as `v1.0.0`. When GitHub has published it, run `scripts/publish-update.sh` and push `appcast.xml`, which is what offers it to existing users. Updates are signed with a key that stays in the maintainer's Keychain, and the app refuses anything else.

## Support

Downstream is free. If it's useful to you, there are [a few ways to help](https://farhanhameeth.tech/support/).

## Licence

[MIT](LICENSE) © Farhan Hameeth. The app includes [FFmpeg](https://ffmpeg.org), built from unmodified source by `scripts/ffmpeg.sh` under the LGPL 2.1; the source is attached to each release. Updates use [Sparkle](https://sparkle-project.org), under its own permissive licence. yt-dlp and Deno are separate projects with their own licences.
