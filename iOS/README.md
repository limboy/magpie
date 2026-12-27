# Music

A personal iPhone music player built with SwiftUI. It plays the audio
files in folders you choose, usually in iCloud Drive — no server, no
accounts, no third-party dependencies.

<p>
  <img src="docs/library.png" width="300" alt="Library with a tab for each folder and a mini player">
  <img src="docs/now-playing.jpg" width="300" alt="Now Playing with cover art and playback controls">
</p>

## Features

- **Folders as the library** — each folder inside the ones you choose
  gets its own tab. Changes made on your Mac show up on the phone.
- **Sorting** — by title, artist, album, length or date added, in either
  direction. The default keeps albums in deeper folders together.
- **iCloud** — files download when played, or ahead of time for offline
  listening. Free the space again whenever you like.
- **Tags** — title, artist, album and cover come from the files, or from
  names like `Artist - Title` when there are no tags.
- **Player** — queue, shuffle, repeat, AirPlay, background audio, and
  Lock Screen and Control Center controls.
- **Synced lyrics** — from an `.lrc` file next to the song, its tags, or
  [LRCLIB](https://lrclib.net). Tap a line to jump to it.
- **Radio** — an endless station built around any track, with
  recommendations from YouTube Music. Songs you like can be saved to your
  folder.

Plays MP3, M4A, M4B, MP4, AAC, ALAC, FLAC, WAV, AIFF and CAF.

## Getting started

You need Xcode with the iOS 26 SDK, and an Apple ID to run on a device.

1. Open `Music.xcodeproj`.
2. To run on a device, set your own team and bundle ID in `project.yml`
   and run `xcodegen generate`, or set them in Xcode under Signing &
   Capabilities.
3. Run the **Music** scheme and choose your music folder.

Some of the code is in [`../Shared`](../Shared), which the Mac app uses too.

The project is generated from `project.yml` by
[XcodeGen](https://github.com/yonaskolb/XcodeGen). Run `xcodegen generate`
after changing settings there or adding files; it overwrites changes made
in Xcode's settings.

## Good to know

- **Your files are never changed or deleted.** The app only adds songs
  you save from Radio.
- **iCloud may evict downloads** when space runs low. To always keep a
  folder, touch and hold it in the Files app and choose Keep Downloaded.
- **Radio uses unofficial YouTube endpoints**, which can change or stop
  working without notice.
- **What leaves your phone:** Radio sends a track's title and artist to
  YouTube Music; lyrics lookups send title, artist, album and length to
  LRCLIB.
