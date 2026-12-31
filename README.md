# MinorDLNA

A media server for macOS written in Swift. Add folders with videos, photos and music and the app makes them available on your home network:

- over **DLNA/UPnP** to TVs and players (primarily LG webOS 22+, with profiles for Samsung, Sony, Panasonic, Hisense, Android TV and Roku too),
- through a **web interface** in a browser (for example Safari on an iPhone), including playback and TV control.

## Features

- The content of added folders is sorted automatically into Movies, Shows, Videos, Photos (including HEIC) and Music. A video with an episode marker (`S01E02`, `1x02`, a season folder) is a show episode, one with a year or release tags (`CZ`, `1080p`, ...) in its name is a movie, the rest are videos. A home video named like an existing movie or show may get its poster and description. Movies and shows can be browsed by year, genre and actor (genres and actors need metadata turned on).
- SQLite index. Folders are also stored as bookmarks (they survive a move or rename) and changes are tracked with FSEvents.
- Direct playback with seeking (`Range`). What a TV or browser cannot play is converted by the app itself: first without re-encoding (remux into MPEG-TS or fragmented MP4), and only when the codecs do not fit it converts audio (AAC, AC-3, FLAC) and video (H.264 with VideoToolbox, HDR mapped to SDR). External `.srt` subtitles.
- Web player: direct or HLS (Safari plays it natively, including seeking), with audio track and subtitle selection.
- Titles, descriptions and posters from Wikidata and Wikipedia in the language of the app (can be turned off).
- In English, and in Czech when the system is in Czech.
- Play to TV, resume from the saved position, remote control.
- Progress of started videos as a red bar in their pictures on the TV, also for videos started from its own menu.
- Menu bar app (server status, web address, number of clients and conversions), with Library, Overview and Settings windows. Launch at login is optional (off by default) and the Mac does not sleep while streaming.

## Requirements

- A Mac with **Apple Silicon (arm64)** and **macOS 26** or later.
- On first launch allow *Local Network*, otherwise TVs will not see the server. The Desktop, Documents and Downloads folders and external or network disks trigger a system permission prompt.

## Installation

Download the latest `MinorDLNA-X.Y.Z.zip` from [GitHub Releases](https://github.com/novami/minor-dlna/releases/latest), unzip it and drag `MinorDLNA.app` to Applications (signed with Developer ID and notarized). Updates are handled by `MinorUpdater` from [minor-swift-core](https://github.com/novami/minor-swift-core), which checks the SHA-256, the signature of the same team, the same Bundle ID and a higher version.

**Upgrading from 1.0:** the Bundle ID changed to `cz.novami.minor.dlna`, so 1.0 does not update itself. Download the new version manually and quit the old one, otherwise both will take the same port. Data is not migrated, so add your libraries again.

## Building from source

Xcode 26+, macOS 26+. The project is based on the [minor-swift-starter](https://github.com/novami/minor-swift-starter) template and the build settings are in `Config/*.xcconfig`.

```bash
xcodebuild test -scheme MinorDLNA -destination 'platform=macOS,arch=arm64'
swiftlint lint --strict
```

Some tests, `Scripts/make-samples.sh` and `Scripts/benchmark.py` use a development ffmpeg (`brew install ffmpeg`) to make reference media. The app does not use it and those tests are skipped without it.

Data: `~/Library/Application Support/cz.novami.minor.dlna` (settings, index), cache `~/Library/Caches/cz.novami.minor.dlna`. Logs: `log stream --predicate 'subsystem == "cz.novami.minor.dlna"'`. Web interface: `http://localhost:8200/`.

## Structure

```text
App/           entry point, AppModel, AppDelegate
Core/          Settings, Status, AppPaths, AppLog
  Server/        HTTP server (Network.framework), router and routes, MediaServer, PathGuard
  SSDP/          SSDP announce and M-SEARCH
  DLNA/          SOAP, DIDL-Lite, GENA, device descriptions, formats
  Store/         SQLite (system library)
Features/      Library, Media, Container (own readers of MKV, MP4, TS and other files), Metadata, Transcode, Renderer (Play to TV), Web, Overview, TV, Settings
Config/        xcconfig: app identity, version, build
Scripts/       sample media and benchmark (development only)
Assets/        app icon source (icon.svg)
Tests/         XCTest
```

Dependencies: only [minor-swift-core](https://github.com/novami/minor-swift-core) (`MinorLog`, `MinorKeychain`, `MinorUpdater`, `MinorUI`). Media is read, remuxed and converted by the app itself with the system codecs (AudioToolbox, VideoToolbox).

## Network and security

Details are in [SECURITY.md](SECURITY.md). The server accepts only clients from private networks, serves only files from added libraries (paths are resolved through symlinks and compared with the library) and the web interface is off for other devices by default until you set a PIN or password (stored in the Keychain).

## License

The app: MIT.

Licenses of the downloaded content: [THIRD-PARTY-LICENSES.txt](App/THIRD-PARTY-LICENSES.txt), also in the app and linked from the About window.

## Contributing and releases

See [CONTRIBUTING.md](CONTRIBUTING.md).
