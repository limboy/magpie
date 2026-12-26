# Music

A personal iOS music player built with SwiftUI. It plays the audio files
in folders you choose, usually in iCloud Drive — no server, no accounts,
no third-party dependencies, just Apple frameworks.

Anything you add, rename or remove on your Mac shows up on the phone, and
songs saved on the phone show up on the Mac.

## Features

- **Folders as the library** — choose one or more folders. Each folder
  directly inside a chosen one gets its own tab; files lying loose in a
  chosen folder get a tab named after it. Deeper folders appear as
  headings within their tab. Folders are looked through at launch, on
  returning to the app, and on pull to refresh.
- **List or grid** — one switch for all folders, remembered. Newest files
  come first; files in deeper folders are in file-name order, for albums
  and courses. Search covers all folders, by title, artist, or album.
- **Tags** — title, artist, album, length and cover are read from the
  files and kept on the phone. Files without tags, and files iCloud
  hasn't downloaded yet, get theirs from the file name: the app works out
  for each folder whether names are "Artist - Title" or "Title - Artist".
- **Player** — queue with an up-next sheet, seek, previous/next. Play and
  Shuffle in the library start a whole folder in order or shuffled.
  Shuffle can also be switched in the now-playing view: on reshuffles
  what's left around the current track, off restores the original order,
  neither interrupts playback. Repeat goes round the queue (the default),
  repeats one song, or stops at the end. Both persist across launches.
- **Playing from iCloud** — a file that isn't on the phone is downloaded
  first, then played. The next track is fetched ahead of time.
- **Downloads** — get single tracks or whole folders for offline
  listening, and free the space again. iCloud does the downloading, so it
  goes on while the app is suspended. Offline, tracks that aren't on the
  phone are dimmed and skipped.
- **Radio** — an endless station built around any track: long-press it
  and choose Start Radio, or use the radio button in the now-playing
  view. Recommendations come from YouTube Music; songs you already
  have play from the library, the rest are streamed. The queue refills
  as it runs low, and stopping radio returns to the queue you had.
- **Saving from Radio** — puts the song into the folder of the track the
  station started from, as `Artist - Title.m4a` with tags and cover.
- **Now playing** — full-screen view with a mini-player and a zoom
  transition between them, ambient background sampled from the cover
  art, an AirPlay route picker, a system volume bar, and a native
  queue sheet.
- **Synced lyrics** — from an `.lrc` file with the same name next to the
  song, then timed lyrics in its tags, then LRCLIB (exact match, then
  fuzzy search). LRCLIB's answers — including misses — are cached on
  disk; a miss is retried after a week.
- **System integration** — Lock Screen / Control Center controls and
  now-playing info (title, artist, album, artwork, scrubbing),
  audio-session interruption handling, and background audio playback.

## Requirements

- Xcode with the iOS 26 SDK (deployment target: iOS 26.0; Swift 6)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) — the Xcode project
  is generated from `project.yml`
- An Apple ID / development team for signing (see below)

## Getting started

```sh
brew install xcodegen   # if you don't have it yet
xcodegen generate       # regenerate Music.xcodeproj from project.yml
open Music.xcodeproj
```

Then select the **Music** scheme, pick a simulator or a connected
device, and run (⌘R).

> **First run:** `project.yml` pins the author's development team
> (`DEVELOPMENT_TEAM: 5P9ZHW7578`) and bundle ID
> (`me.limboy.music`). For your own build, set your team in Xcode's
> Signing & Capabilities (or edit `project.yml` and re-run
> `xcodegen generate`), and consider changing the bundle ID. Edit
> `project.yml` — not the generated `.pbxproj` — when changing
> project settings.

The app is iPhone-only (`TARGETED_DEVICE_FAMILY: 1`), portrait, and
always dark.

## Project structure

```
Music/
├── MusicApp.swift          App entry, root view, background-download wake-up
├── Models/
│   └── Track.swift         Tracks, covers, library sections
├── Services/
│   ├── Library.swift       Chosen folders, their tracks, what's known about each file
│   ├── FolderScanner.swift Finds audio files and tells which are on the phone
│   ├── AudioTags.swift     Reads tags and covers
│   ├── FileNames.swift     Title and artist from file names
│   ├── CloudFile.swift     Downloads files from iCloud and evicts them
│   ├── Downloads.swift     Download states, saving radio songs, connectivity
│   ├── RadioFile.swift     Makes a tagged m4a from a radio song
│   ├── Player.swift        AVPlayer, queue/shuffle, remote commands
│   ├── Radio.swift         Radio stations: picks songs, keeps the queue filled
│   ├── YouTubeMusic.swift  Recommendations and audio streams for Radio
│   ├── SongMatcher.swift   Recognizes the same song under different credits
│   ├── Lyrics.swift        LRC parsing + LRCLIB client, disk cache
│   └── ImageCache.swift    Decoded covers in memory
└── Views/
    ├── LibraryView.swift   Header, search, folder tabs, track list
    ├── FolderViews.swift   First-run screen, folder management
    ├── NowPlayingView.swift Full-screen player, lyrics, queue
    ├── MiniPlayer.swift    Bottom mini player
    ├── RadioViews.swift    Radio icon, menu item, error alert
    ├── DownloadViews.swift Download badges, menu items, storage sheet
    └── Components.swift    Artwork, scrubber, glass buttons
design/                     App-icon artwork sources (incl. make_vinyl_icon.py)
project.yml                 XcodeGen spec — source of truth for the project
```

State is held in `@Observable` services (`Library`, `Player`, `Radio`,
`LyricsService`, `Downloads`, `Connectivity`) injected through the
SwiftUI environment from `MusicApp`. The app uses Swift 6 concurrency
with `MainActor` as the default isolation.

## Notes

- **No dependencies.** Everything is built on SwiftUI, AVFoundation,
  MediaPlayer, and Network — there is no `Package.resolved`.
- **No iCloud entitlement.** Access comes from the system folder picker
  and is kept with a security-scoped bookmark, so a free developer
  account is enough. Folders under On My iPhone work too.
- **Your files are never changed or deleted.** The only thing the app
  writes to your folders is songs saved from Radio.
- **iCloud decides what stays on the phone.** It may evict downloads when
  space runs low. To always keep a folder, touch and hold it in the Files
  app and choose Keep Downloaded.
- **Covers and tags need the file.** Until a file has been on the phone
  once, its title and artist come from the file name and it has no cover.
  They're remembered after that, also when the file is evicted.
- **Radio uses unofficial YouTube endpoints.** No account or key, but
  they can change without notice, and YouTube sometimes answers with a
  bot check; the app waits a few seconds and tries again. Starting
  radio sends the track's title and artist to YouTube Music.
- **Lyrics from LRCLIB.** `https://lrclib.net` — free, no API key.
  Requests identify as `Music/1.0 (iOS)`.
