# Magpie

A native macOS 26+ audio player for your local library, with a radio that finds similar songs. Written in SwiftUI + AVFoundation. There's an [iPhone app](#iphone-app) too.

![The song list, with collections and folders in the sidebar and the player bar at the bottom](assets/screenshots/library.png)

[Download](#download) · [Features](#features) · [Radio](#radio) · [iPhone app](#iphone-app) · [Build](#build)

## Two modes

- **List mode**: collections and their folders in the sidebar, a song table, and a floating player bar with transport controls, artwork, progress, Radio, Up Next and lyrics. The toolbar has a filter/sort menu (All Songs / Only Favorites, sort order) and search, which can look in everything or just titles, artists or albums.
- **Player mode**: a full-window player with large artwork, synced lyrics (click a line to seek), and a backdrop tinted by the artwork.

Switch modes with ⇧⌘F, or click the artwork in the player bar to open the player and its close button to go back. Each mode keeps its own window size, so the player can stay small.

<p align="center">
  <img src="assets/screenshots/player.png" width="67%" alt="The player, with large artwork and synced lyrics">
  <img src="assets/screenshots/mini-player.png" width="31.5%" alt="The player in a small window, without lyrics">
</p>

## Features

- Add folders as collections (⌘O or drag & drop). Folders are watched live with FSEvents: added, renamed, deleted and retagged files show up within about a second. ⌘R forces a full rescan.
- Browse a collection's subfolders as a collapsible tree in the sidebar.
- Reads title, artist, album, duration and artwork, falling back to `cover.jpg`/`folder.jpg` next to the files. Metadata is cached.
- Lyrics: a sidecar `.lrc` first, then [LRCLIB](https://lrclib.net). Lyrics are cached on disk.
- Audiobooks (`.m4b`/`.m4a` with embedded chapters) work like folders: double-click to open one (⌘[ to go back), and its chapters are plain tracks there, queued only with each other. A collection's own queue skips books. A book resumes in the chapter you left it; play counts belong to the whole book, while the book and each chapter are starred separately (starred chapters show up in Favorites).
- Radio: endless similar songs from any song or selection (see [Radio](#radio)).
- Up Next: Play Next and Add to Queue from a song's context menu.
- Favorites, play counts, shuffle, repeat (all/one), playback speed (0.5×–2×).
- Right-click the table header to choose columns; Get Info shows a song's details.
- Reopens the last song where you left off. Long tracks (≥10 min) remember their position.
- Now Playing / Control Center integration and media keys.
- Shortcuts: Space play/pause · ⌘←/→ previous/next · ⇧⌘←/→ ±15s · ⌘↑/↓ volume · ⌘L favorite · ⌘U lyrics · ⌘F search · ⌘, settings.
- Formats: MP3, AAC/M4A/M4B, ALAC, FLAC, WAV, AIFF, CAF. OGG isn't supported by AVFoundation.

![An audiobook opened in the song list, showing its chapters](assets/screenshots/audiobook.png)

## Radio

Right-click one or more songs and choose **Start Radio**, or click the Radio button in the player bar. Magpie queues similar songs and keeps adding more as you listen. Stopping Radio brings back the queue you had before.

Songs already in your library play from your own files (you can turn this off). The rest come from the source chosen in Settings (⌘,):

| Source | Plays | Needs |
| --- | --- | --- |
| Apple Music Preview (default) | 30-second previews | Nothing |
| YouTube Music | Full tracks | Nothing; [yt-dlp](https://github.com/yt-dlp/yt-dlp) as an optional fallback |
| NetEase Cloud Music (网易云音乐) | Full tracks | Nothing; a `MUSIC_U` cookie for VIP songs and lossless |

<p align="center">
  <img src="assets/screenshots/radio-settings.png" width="560" alt="Settings, with the music sources Radio can use">
</p>

**Check Connection** in Settings tests the selected source. Full tracks can be downloaded into the current folder. M4A files are saved with tags and artwork; MP3 and FLAC need `ffmpeg` for that. Previews can't be downloaded.

YouTube Music relies on unofficial endpoints, which can change or stop working without notice. YouTube also turns some requests away with a bot check; Magpie retries, then uses `yt-dlp` if it's installed (`brew install yt-dlp`). If YouTube keeps asking to sign in, choose your browser under Browser Cookies in Settings so `yt-dlp` can use its cookies.

### Custom sources

A source is a folder with a `plugin.json` manifest and a JavaScript file that exports `search` and `stream`, and optionally `recommend`. Put it in `~/Library/Application Support/com.limboy.magpie/resolvers/`, restart Magpie, and select it in Settings. A source's script can only reach the hosts listed in its manifest, and custom sources can't run commands.

[`examples/resolvers/subsonic`](examples/resolvers/subsonic) is a working example for Navidrome and other Subsonic servers.

## Download

Download the latest signed and notarized release from [GitHub Releases](https://github.com/limboy/magpie/releases/latest). Choose the `.dmg`, open it, and drag Magpie to your Applications folder.

Magpie requires macOS 26 or later. Once installed, it can check for future updates automatically or from **Magpie → Check for Updates…**.

## Build

Requires Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
xcodebuild -project Magpie.xcodeproj -scheme Magpie -configuration Debug -derivedDataPath build build
open build/Build/Products/Debug/Magpie.app
```

The checks in `Tests/` are standalone programs, each compiled and run by its own script. All but `check-radio.sh`, `check-shared.sh` and `check-sort.sh` need `ffmpeg`.

```bash
bash scripts/check-playback.sh       # player, queue and radio sessions
bash scripts/check-chapters.sh       # audiobook chapters
bash scripts/check-radio.sh          # recommendations and track matching
bash scripts/check-plugins.sh        # radio sources
bash scripts/check-remote-stream.sh  # streaming
bash scripts/check-shared.sh         # code shared with the iPhone app
bash scripts/check-sort.sh           # sorting in the iPhone app
```

`check-plugins.sh --live` also tests against the real YouTube Music and NetEase.

## iPhone app

[`iOS/`](iOS) is a separate iPhone player (iOS 26+) for the audio files in folders you choose, usually in iCloud Drive.

<p align="center">
  <img src="assets/screenshots/iphone-library.png" width="24%" alt="iPhone library in light mode">
  <img src="assets/screenshots/iphone-library-dark.png" width="24%" alt="iPhone library in dark mode">
  <img src="assets/screenshots/iphone-player.png" width="24%" alt="iPhone player">
  <img src="assets/screenshots/iphone-lyrics.png" width="24%" alt="iPhone player with synced lyrics">
</p>

- Each folder gets its own tab, sorted by title, artist, album, length or date added.
- iCloud files download when played, or ahead of time for offline listening.
- Synced lyrics, a queue, AirPlay, background audio and Lock Screen controls.
- Radio, with recommendations and full tracks from YouTube Music.
- Light and dark mode.

Build it from its own Xcode project, as described in [`iOS/README.md`](iOS/README.md).

`Shared/` holds the code both apps use: song matching, `.lrc` parsing, and the LRCLIB and YouTube Music clients. After adding or removing files there, run `xcodegen generate` in the root and in `iOS/`.

## Releasing

Magpie updates itself with [Sparkle](https://sparkle-project.org) (Magpie → Check for Updates…, and automatically in Release builds). Its feed is the `appcast.xml` attached to the latest GitHub release.

```bash
scripts/release.sh 0.2.0 notes.md
```

This sets the version, commits it, tags `v0.2.0` (with the notes as its message) and pushes. The Release workflow then builds the app, signs it with the Developer ID, notarizes it, signs the zip for Sparkle, builds a signed and notarized DMG, writes `appcast.xml`, and publishes the GitHub release with all three. Without a notes file, the notes are the commit subjects since the last tag.

The workflow needs these repository secrets: `CSC_LINK` (the Developer ID Application certificate as a base64 `.p12`), `CSC_KEY_PASSWORD` (if the `.p12` has one), `APPLE_API_KEY` (an App Store Connect API key's `.p8` contents), `APPLE_API_KEY_ID`, `APPLE_API_ISSUER`, and `SPARKLE_PRIVATE_KEY` (from `generate_keys -x`).

`LOCAL=1 scripts/release.sh …` builds and publishes from your Mac instead, signing updates with the Sparkle key in your Keychain; set `DEVELOPER_ID` and the `APPLE_API_*` variables to sign and notarize too. `scripts/build-release.sh` alone builds into `dist/` without touching git or GitHub.

## License

Magpie is licensed under the [MIT License](LICENSE).
Copyright © 2026 Limboy.

Magpie uses [Sparkle](https://sparkle-project.org) (MIT) for software updates, [LRCLIB](https://lrclib.net) for lyrics, and the Deezer and iTunes Search APIs for Radio recommendations and previews.
