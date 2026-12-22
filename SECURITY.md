# Security

## Reporting vulnerabilities

Do not report a vulnerability in a public issue. Use *Security → Report a vulnerability* in this GitHub repository (a private report). I reply as I can. MinorDLNA is a single-author project with no guaranteed response time.

Only the latest released version is supported.

## Threat model and known limitations

- The server listens on the local network without authentication (DLNA has none). Every connection from an address outside private, link-local and loopback networks is rejected at once. Connections over a VPN are rejected too, and so are requests whose `Host` header is not an address or a local name (protection against DNS rebinding). The app opens nothing on the router or the internet. So anyone on the home network can browse and download media, even when the web interface is off.
- Only files from added libraries are served and read by the app. A path is resolved to its real location (symlinks, `..`), checked to lie inside a library, and requests with `..` in the path get 403. Files are streamed in chunks.
- Limits: header up to 16 kB and 64 fields, body up to 1 MB, URI up to 4 kB, at most 128 concurrent connections, timeouts for reading the request and for sending, and concurrent conversions are limited.
- Media files are read and decoded by the app's own Swift code and the system codecs, inside the app's process. A file built to break a parser or a decoder can stop the app. Add only folders whose content you trust.
- The web interface is **off by default** for other devices. Once turned on it requires a PIN or password (PBKDF2-SHA256, the hash is stored in the Keychain, attempts are limited per address and in total). From this Mac (loopback) it works without signing in. The connection is not encrypted, so the password and the content travel over the local network as plain HTTP. A content security policy keeps the page from loading anything from elsewhere and from being framed by another site.
- TV responses are accepted only from the TV's own address and without redirects. Event subscriptions are limited.
- Metadata download (on by default) sends movie and show titles to Wikidata and Wikipedia.
- Updates: `MinorUpdater` downloads from GitHub Releases over HTTPS and verifies the SHA-256, the Developer ID signature of the same team, the Bundle ID and a higher version.
- The app is signed with Developer ID, uses the hardened runtime and is notarized. It is not sandboxed (it must read arbitrary folders and listen on the network). It runs no external programs and downloads no code except its own updates.
- The repository contains no keys or certificates. Release secrets live only in GitHub Secrets.
- Logs (`os.Logger`) do not contain full file paths at the info level. Paths appear only at the debug level and are masked in release builds.
