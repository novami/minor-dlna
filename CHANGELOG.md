# Changelog

## Unreleased

## 1.8.0

- MinorDLNA is in English now: the app, the web page and the folders shown on the TV. When the system is in Czech, it stays in Czech. The language of one app can be chosen in System Settings › General › Language & Region.
- In English, titles and descriptions of movies and shows are English too and English subtitles are preferred. Those downloaded in the other language are looked up again.
- Tabs of the settings window are in one frame, the selected one has the accent color.
- Fixed: the settings showed a version that waits for an administrator, and why an update failed, in English.

## 1.7.0

- The line beside the sidebar is easier to see, pictures have rounder corners and the text below the names is larger.

## 1.6.0

- Started videos have a red bar at the bottom of their picture on the TV, as far as you have watched. TVs show no progress of network videos themselves.
- The position is remembered also for videos started from the menu of the TV, so the app and the web page offer to continue there. It is estimated from what the TV downloads and can be a minute off after a pause.
- The app never restarts by itself for an update. A new version is downloaded and verified in the background and installed when you quit, or at once with Restart and Update in the menu, which asks first while something plays. After 7 days without the update the menu bar icon gets a dot.
- Fixed: the menu of TVs shows a checkmark at the chosen one on macOS 27, and the name of the TV does not end right at the edge of its button.
- Fixed: a TV that leaves in the middle of a video no longer keeps the Mac awake on macOS 26.

## 1.5.1

- Fixed: after an update the app works at once. The message about it shows in a window of its own that nothing waits for.

## 1.5.0

- An app in a folder that cannot be written to (such as /Applications on a managed Mac) updates into ~/Applications and asks for the password of an administrator only when that fails.
- Security: An update that needs the password of an administrator is checked again right before it replaces the app. The old one comes back when the replacement fails, and the window no longer waits for the password.

## 1.4.1

- Fixed: the app no longer hangs on "installing and restarting" after it downloads an update.

## 1.4.0

- Folders, categories, years, genres, actors, seasons and artists show a collage of the posters, frames, photos or covers inside them, on the TV, on the web page and in the app.

## 1.3.1

- Fixed: damaged media files no longer stop the app while the library is scanned, a thumbnail is made or a file is converted.
- Security: requests, TV replies and subtitles with nonsense numbers no longer stop the app.
- Security: other sites cannot show the web page in a frame.

## 1.3.0

- ffmpeg is gone. Probing, remuxing (MKV, MP4, MPEG-TS, AVI, MPEG-PS to MPEG-TS and fragmented MP4), audio and video conversion and thumbnails run on the app's own code and the system codecs (AudioToolbox, VideoToolbox). The app is smaller, has no LGPL component and starts conversion faster with less CPU and memory.
- Own AC-3, FLAC and Vorbis support; HDR is mapped to SDR when it has to be converted.
- DTS (core) is converted for TVs that do not decode it, when it does not use ADPCM prediction, whose coefficient tables are not in the public specification. High frequency subbands coded with vector quantization are left silent for the same reason.
- MPEG-4 Part 2 (DivX, Xvid) is decoded by the app's own decoder, with B-frames, quarter-pel motion, four vectors per macroblock and both quantisation methods, so such files are converted for TVs and browsers and get thumbnails. Interlaced, GMC and data-partitioned streams stay in direct play. VP9 is decoded by VideoToolbox.
- VC-1 (WMV 9, simple, main and advanced profile) is decoded by the app's own decoder written from SMPTE ST 421, with B pictures, interlaced frames and field pictures, loop filter, overlap smoothing and intensity compensation, so such files are converted for TVs and browsers and get thumbnails. Multiple resolutions, range reduction and slices stay in direct play.
- Not converted any more (the original is offered for direct play instead): TrueHD and WMA audio, WMV 7/8 and MS MPEG-4, AV1 without hardware decoding, Dolby Vision profile 5.
- HEVC in MPEG-TS plays in the web player (copied for browsers with HEVC, converted to H.264 for the others).
- The web page skips by 10 and 60 seconds back and forward on the TV.
- Fixed: the sliders on the web page no longer stick out of their row and line up with their track.
- Fixed: descriptions from Wikipedia name their source article and its licence. Existing ones are looked up again.
- Fixed: the web page and TV errors no longer show English messages such as "Load failed".

## 1.2.0

- The app ships a third-party license file, linked from the About window, and each release has the FFmpeg source archive attached.
- About window: the version is shown once, with a description, project links, the author and the used sources. It opens from the menu bar menu too.
- Fixed: launch arguments are no longer treated as files to open, which raised an alert that the file cannot be opened.
- After a restart for an update the app says that it was updated, and a failed automatic update is reported once.

## 1.1.7

- Fixed: the automatic update check starts with the app, not only after the main window opens. It runs every hour.
- Settings are validated, SSDP answers and replies of devices are size-limited, searching runs in SQL and old play state is pruned.

## 1.1.6

- Settings › Updates: the last check time is also updated when the check fails, and the reason is shown in red.

## 1.1.5

- Fixed: an app that macOS runs from a temporary read-only copy (the quarantine mark was not removed) can now update. Settings › Updates offers to remove the quarantine mark and restart.

## 1.1.4

- Update downloads show their progress.
- Settings tabs have no hover effect and rows are edited in a sheet.

## 1.1.3

- The Updates tab in Settings is the same in every Minor app: one automatic updates switch, current version, last check and a check-and-update button.
- The Conversion tab has its own icon.
- The Dock icon shows while the main window or Settings is open.

## 1.1.2

- Updates are installed automatically (the app restarts). It waits while something is being streamed, and the option can be turned off in Settings.
- An app that runs from a temporary read-only copy (a quarantined app not moved by Finder) now says how to fix it instead of opening GitHub.

## 1.1.1

- Fixed: movies without a year in the name (for example "Film 1 CZ dabing" or a year after "=") were put into Videos instead of Movies. After the update they are moved on the next library scan.

## 1.1.0

- The library type is no longer chosen. The content of folders is sorted automatically into Movies, Shows, Videos, Photos and Music, and the root shows these categories straight away, merged from all folders.
- Movies and shows can be browsed by year, genre and actor.
- An item can be marked as unwatched in the app and on the web. The playback position is kept even after the file is renamed.
- Stricter network protection: `Host` header check, no connections over a VPN, timeouts, a total limit on sign-in attempts, TV responses accepted only from the TV's own address.
- ffmpeg 9.1 with only the `file` and `pipe` protocols and the needed formats and codecs (half the size).
- Fixed: the server no longer stops responding after a larger number of connections.
- Fixed: one faulty title no longer stops the metadata download, the server announces itself again after an IP address change, failed thumbnails are retried, and a search with many matches returns the first ones alphabetically.
- Fixed: playback position and "watched" are shown also for files reachable through a symlink.
- Fixed: a library folder that is itself a symlink is now scanned too.
- Fixed Czech plural forms of item counts, an untitled episode is named "Episode 1", and the web playback buttons have labels for screen readers.
- The app is built on the shared base [minor-swift-core](https://github.com/novami/minor-swift-core) and the minor-swift-starter template: Xcode project, `Config/*.xcconfig`, CI, releases and updates from reusable workflows, `MinorLog` logging, the web password in the Keychain (`MinorKeychain`) and `MinorUpdater` updates.
- **New Bundle ID `cz.novami.minor.dlna`** (previously `cz.minordlna.app`). Version 1.0 does not update itself and data is not migrated.
- The HTTP server and SSDP use Network.framework (`NetworkListener`), without Hummingbird, SwiftNIO and other libraries. SSDP multicast goes through BSD sockets, because Network.framework does not deliver multicast without an entitlement.
- ffmpeg is bundled (an LGPL build from the official source, `Scripts/build-ffmpeg.sh`) and is no longer looked up in Homebrew. Without libx264, video is encoded only through VideoToolbox and the "Convert in hardware" option is gone.
- Stricter protection: a file outside the libraries is not served (symlinks are resolved), header and body limits, 403 on `..` in the path, the web interface from the LAN is off until a PIN or password (at least 6 characters) is set.
- Libraries are also stored as bookmarks, so a moved or renamed folder is found again.
- The Mac does not sleep during streaming and conversion. On quit the server sends `ssdp:byebye` and stops ffmpeg.
- macOS 26 minimum, Apple Silicon only. Tests in XCTest. SwiftLint is required.
- Removed: the custom updater with Ed25519, `packaging/`, the Makefile, custom workflows and `docs/SWIFT.md`.

## 1.0.0

The first release of the pure Swift app.
