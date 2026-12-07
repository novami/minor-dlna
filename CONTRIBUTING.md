# Contributing

- Build and tests: `xcodebuild test -scheme MinorDLNA -destination 'platform=macOS,arch=arm64'` (the first run builds ffmpeg through `Scripts/build-ffmpeg.sh`). Style is enforced by `swiftlint lint --strict` (configuration in `.swiftlint.yml`, CI runs it with `--strict`).
- The target platform is macOS 26+ on Apple Silicon. Swift 6 with strict concurrency and `MainActor` as the default isolation. Network and data code belongs in `Core/` and `Features/` and is `nonisolated` or an actor. External libraries only by agreement. `minor-swift-core` and the bundled ffmpeg (LGPL build only) are allowed.
- Indent with tabs (`.editorconfig`). Keep comments short and only where the code is not enough. Cover new behavior with a small test in `Tests/` (XCTest).
- Commit messages: lowercase, past tense, one logical change.
- A pull request runs CI (`.github/workflows/ci.yml`): `lint / swiftlint` and `test / xctest` from minor-swift-core. Tests of own branches run only after the merge to `main`, so run the whole suite before every push. A release needs passed tests of its commit.

## Releases (maintainer only)

1. Bump `MARKETING_VERSION` in `Config/Version.xcconfig` (only `major.minor.patch`) and update `CHANGELOG.md`.
2. After merging to `main`: `git tag X.Y.Z && git push origin X.Y.Z` (the tag has no "v") starts `release.yml`.
3. The repository must have the secrets `DEVELOPER_ID_P12`, `DEVELOPER_ID_P12_PASSWORD`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` and `DEVELOPMENT_TEAM` set in `Config/App.xcconfig`. **Without them the release fails.**

## Naming

Folders in the repository start with a capital letter (except `.github`). Documentation is only README, CHANGELOG, SECURITY and CONTRIBUTING. History and proposals belong in git, not in files.
