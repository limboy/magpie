# Music

A personal iOS music player built with SwiftUI. It streams and plays a
self-hosted library served from PocketBase — no accounts, no third-party
dependencies, just Apple frameworks.

Browse by category (Songs, Jazz, Piano), play with a persistent shuffle
mode, follow synced lyrics in the now-playing view, and download tracks
for offline listening. Downloads run on a background `URLSession`, so
they keep going when the phone locks or the app is suspended, and
finished files are handed back to the app when iOS wakes it.

## Features

- **Library** — paginated sync from PocketBase (`200` per page, newest
  first), cached to disk so the library opens instantly and refreshes
  in the background. Pull to refresh, tap to sync; search by title,
  artist, or album.
- **Categories** — Songs as a list, Jazz and Piano as a cover grid,
  each with its own accent color, in a horizontally paging layout.
- **Player** — queue with an up-next sheet, seek, previous/next with
  wraparound, play-all, and a shuffle *mode* (not just an action):
  turning it on reshuffles the remaining queue around the current
  track, turning it off restores the original order without
  interrupting playback. The shuffle state persists across launches.
- **Radio** — an endless station built around any track: long-press it
  and choose Start Radio, or use the radio button in the now-playing
  view. Recommendations come from YouTube Music; songs you already
  have play from the library, the rest are streamed. The queue refills
  as it runs low, and stopping radio returns to the queue you had.
  Downloading a radio song adds it to the library on this phone, next
  to the ones from PocketBase.
- **Now playing** — full-screen view with a mini-player and a zoom
  transition between them, ambient background sampled from the cover
  art, an AirPlay route picker, a system volume bar, and a native
  queue sheet.
- **Synced lyrics** — from the track's own `meta.lrc` first, then
  LRCLIB (exact match, then fuzzy search). Instrumental tracks skip
  the lookup entirely. Results — including misses — are cached on
  disk; a miss is retried after a week.
- **Offline downloads** — per-track or bulk (whole category) via a
  background `URLSession` that survives locking, suspension, and
  termination. Files live in Application Support (excluded from
  iCloud backup), artwork is prefetched alongside, storage usage is
  shown in the Downloads sheet, and files for tracks deleted from
  PocketBase are pruned — but only after a successful sync, so a
  network error never deletes downloads. Offline, only downloaded
  tracks are playable; the rest are dimmed and skipped.
- **System integration** — Lock Screen / Control Center controls and
  now-playing info (title, artist, album, artwork, scrubbing),
  audio-session interruption handling, and background audio playback.

## Requirements

- Xcode with the iOS 26 SDK (deployment target: iOS 26.0; Swift 6)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) — the Xcode project
  is generated from `project.yml`
- An Apple ID / development team for signing (see below)
- A PocketBase instance with a public `music` collection (see
  [Backend](#backend)), or reach for the author's server at
  `https://pb.limboy.me` as-is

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

## Backend

The library comes from a public PocketBase `music` collection. The
base URL is hardcoded in `Music/Services/PocketBase.swift`
(`https://pb.limboy.me`) — point it at your own PocketBase to use a
different library.

Collection fields:

| Field      | Type | Notes                                        |
|------------|------|----------------------------------------------|
| `name`     | text | Track title                                  |
| `singer`   | text | Artist                                       |
| `album`    | text | Album (may be empty)                         |
| `type`     | enum | `song`, `jazz`, or `piano`                   |
| `duration` | text | `"mm:ss"` — a hint; the real duration wins   |
| `cover`    | file | Cover art                                    |
| `song`     | file | Audio file                                   |
| `created`  | date | Sort key (`-created`)                        |
| `meta`     | json | Optional; `{"lrc": "..."}` embeds synced lyrics |

Files are fetched through PocketBase's file API
(`api/files/music/<record>/<file>`), with thumbnails requested as
`?thumb=<size>x<size>` (100 / 400 / 600).

## Project structure

```
Music/
├── MusicApp.swift          App entry, root view, background-download wake-up
├── Models/
│   └── Track.swift         Track record, categories, tolerant decoding
├── Services/
│   ├── PocketBase.swift    Minimal PocketBase API client
│   ├── Library.swift       Library sync + on-disk snapshot, songs saved from Radio
│   ├── Player.swift        AVPlayer, queue/shuffle, remote commands
│   ├── Radio.swift         Radio stations: picks songs, keeps the queue filled
│   ├── YouTubeMusic.swift  Recommendations and audio streams for Radio
│   ├── SongMatcher.swift   Recognizes the same song under different credits
│   ├── Downloads.swift     Background-session downloads, connectivity
│   ├── Lyrics.swift        LRC parsing + LRCLIB client, disk cache
│   └── ImageCache.swift    Artwork memory/disk cache
└── Views/
    ├── LibraryView.swift   Header, search, category pages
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
- **Self-hosted data.** The default backend is the author's personal
  PocketBase; whether a library is reachable there depends on that
  server. Point `PocketBase.base` at your own instance to make the
  app fully yours.
- **Radio uses unofficial YouTube endpoints.** No account or key, but
  they can change without notice, and YouTube sometimes answers with a
  bot check; the app waits a few seconds and tries again. Starting
  radio sends the track's title and artist to YouTube Music.
- **Songs saved from Radio are local.** They're listed in
  `saved.json`, in the category of the track the station started from,
  and are never sent to PocketBase. Syncing leaves them alone.
- **Lyrics from LRCLIB.** `https://lrclib.net` — free, no API key.
  Requests identify as `Music/1.0 (iOS)`.
