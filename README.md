# MinorDLNA

A media server for macOS written in Swift. Add folders with videos, photos and music and the app makes them available on your home network:

- over **DLNA/UPnP** to TVs and players (primarily LG webOS 22+, with profiles for Samsung, Sony, Panasonic, Hisense, Android TV and Roku too),
- through a **web interface** in a browser (for example Safari on an iPhone), including playback and TV control.

## Features

- The content of added folders is sorted automatically into Movies, Shows, Videos, Photos (including HEIC) and Music. A video with an episode marker (`S01E02`, `1x02`, a season folder) is a show episode, one with a year or release tags (`CZ`, `1080p`, ...) in its name is a movie, the rest are videos. A home video named like an existing movie or show may get its poster and description. Movies and shows can be browsed by year, genre and actor (genres and actors need metadata turned on).
- SQLite index. Folders are also stored as bookmarks (they survive a move or rename) and changes are tracked with FSEvents.
- Direct playback with seeking (`Range`). What a TV or browser cannot play is converted with ffmpeg: first without re-encoding (remux), and only when the codecs do not fit it re-encodes (VideoToolbox, AAC). External `.srt` subtitles.
- Web player: direct or HLS (Safari plays it natively, including seeking), with audio track and subtitle selection.
- Czech titles, descriptions and posters from Wikidata and Wikipedia (can be turned off).
- Play to TV, resume from the saved position, remote control.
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
./Scripts/build-ffmpeg.sh                    # LGPL ffmpeg and ffprobe into build/ffmpeg/out (the first run takes a few minutes)
xcodebuild test -scheme MinorDLNA -destination 'platform=macOS,arch=arm64'
swiftlint lint --strict
```

The app build runs `Scripts/build-ffmpeg.sh` itself (the *Build ffmpeg* phase). A finished result is rebuilt only when the script or the version changes.

Data: `~/Library/Application Support/cz.novami.minor.dlna` (settings, index), cache `~/Library/Caches/cz.novami.minor.dlna`. Logs: `log stream --predicate 'subsystem == "cz.novami.minor.dlna"'`. Web interface: `http://localhost:8200/`.

## Structure

```text
App/           entry point, AppModel, AppDelegate
Core/          Settings, Status, AppPaths, AppLog
  Server/        HTTP server (Network.framework), router and routes, MediaServer, ffmpeg tools, PathGuard
  SSDP/          SSDP announce and M-SEARCH
  DLNA/          SOAP, DIDL-Lite, GENA, device descriptions, formats
  Store/         SQLite (system library)
Features/      Library, Media, Container (own readers of MKV, MP4, TS and other files), Metadata, Transcode, Renderer (Play to TV), Web, Overview, TV, Settings
Config/        xcconfig: app identity, version, build
Scripts/       build-ffmpeg.sh
Assets/        app icon source (icon.svg)
Tests/         XCTest
```

Dependencies: only [minor-swift-core](https://github.com/novami/minor-swift-core) (`MinorLog`, `MinorKeychain`, `MinorUpdater`) and ffmpeg as a bundled binary. No other external libraries.

## Network and security

Details are in [SECURITY.md](SECURITY.md). The server accepts only clients from private networks, serves only files from added libraries (paths are resolved through symlinks and compared with the library) and the web interface is off for other devices by default until you set a PIN or password (stored in the Keychain).

## License

The app: MIT.

**ffmpeg:** the app bundles (`Contents/Helpers/ffmpeg`, `ffprobe`) ffmpeg 9.1 built as **LGPL v2.1+** (`--disable-gpl --disable-nonfree`, without libx264 and libx265, video is encoded with VideoToolbox) and only with the containers, codecs and filters the app uses (the list is in the script). Source of the exact version: <https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz> (SHA-256 `1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433`), build steps: [Scripts/build-ffmpeg.sh](Scripts/build-ffmpeg.sh). The source archive is also attached to each release. ffmpeg runs as a separate process and the app does not link it.

Licenses of the bundled software and of the downloaded content: [THIRD-PARTY-LICENSES.txt](App/THIRD-PARTY-LICENSES.txt), also in the app and linked from the About window.

## Contributing and releases

See [CONTRIBUTING.md](CONTRIBUTING.md).
