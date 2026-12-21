# MinorDLNA

Swiftový mediální server pro macOS (DLNA/UPnP + web, cíl LG webOS 22+). Přehled, build a struktura: `README.md`; pravidla přispívání a vydání: `CONTRIBUTING.md`. Kód, komentáře a commity anglicky/stručně podle zvyklostí repa, texty pro uživatele v aplikaci česky, dokumentace (.md) anglicky.

## Pravidla
- Složky v repu velkým písmenem (výjimka `.github`). Dokumentace jen README, CHANGELOG, SECURITY, CONTRIBUTING; žádné návrhy/plány v souborech.
- Závislosti jen `minor-swift-core`. Média zpracovává vlastní kód a systémové kodeky.
- Testy: `xcodebuild test -scheme MinorDLNA -destination 'platform=macOS,arch=arm64'`; lint `swiftlint lint --strict`. SSDP/multicast testy běží jen mimo sandbox nástroje.
