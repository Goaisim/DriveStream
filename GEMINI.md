# DriveStream Standing Instructions (Google Antigravity)

## Dual-Platform Parity Law

DriveStream is a synchronized dual-platform monorepo targeting two platforms:
- **iOS:** `Sources/*.swift`, `project.yml`, and `.github/workflows/build-ipa.yml` (`DriveStream-unsigned.ipa`)
- **Android TV / Fire TV:** `android/app/src/main/java/com/drake/drivestream/*.kt`, `android/app/build.gradle.kts`, `android/app/src/main/AndroidManifest.xml`, and `.github/workflows/build-apk.yml` (`DriveStream-firetv.apk`)

Whenever the user asks for **any** new feature, UI change, ad-block update, metadata tweak, player fix, or bug fix (unless explicitly scoped to a single platform):
1. Implement the change in **BOTH** the iOS Swift codebase (`Sources/`) **AND** the Android TV Kotlin codebase (`android/app/src/main/java/com/drake/drivestream/`) in the **same turn and commit**.
2. Preserve **identical** cross-platform JSON schemas (`DriveStreamSyncState`, version `1`) and field names/units across `Sources/SyncManager.swift` and `android/app/src/main/java/com/drake/drivestream/SyncManager.kt`:
   - `version` (`Int` = `1`)
   - `savedLinks` (`id` UUID string, `title`, `urlString`, `dateAdded` Unix epoch seconds `Double`)
   - `deletedLinkIds` (map of lowercase UUID string -> Unix epoch seconds `Double`)
   - `watchProgress` (map of Drive `fileId` -> `{ positionSeconds, durationSeconds, updatedAt }` Unix epoch seconds `Double`)
   - `customCovers` (map of normalized show key -> `{ posterUrl, tvmazeShowId, updatedAt }`)
3. Preserve shared OAuth and Companion Server contracts:
   - Google OAuth scopes: `https://www.googleapis.com/auth/drive.readonly` + `https://www.googleapis.com/auth/drive.appdata`
   - Cloud sync file: `drivestream_sync.json` in Google Drive `appDataFolder`
   - Android TV LAN peer sync endpoints on port `8766`: `GET /api/sync` and `POST /api/sync`
4. Verify before finishing that `.github/workflows/build-ipa.yml` and `.github/workflows/build-apk.yml` both trigger on `push` to `main` so every commit produces matching `DriveStream-unsigned.ipa` and `DriveStream-firetv.apk` build artifacts.

## DVD `.iso` Playback & Local Proxy (`:8765`)

- **Detection & Parsing:** Both `DriveService.swift`/`DriveService.kt` include `.iso` files (case-insensitive suffix or `application/x-iso9660-image`, plus `application/octet-stream`/`application/x-cd-image` when filename ends with `.iso`). `TMDBService.swift`/`MetadataService.kt` parse Season/Volume/Disc labels (e.g., `Season 1 • Disc 1`) while keeping clean show/movie titles for artwork lookup; cards/rows display a `DVD ISO` badge.
- **Block-Cached Streaming Proxy:** `LocalStreamProxy.swift` and `LocalStreamProxy.kt` serve `/stream/<fileId>.iso` (with `Content-Type: application/x-iso9660-image`), `/stream/<fileId>`, and `/stream?fileId=<fileId>` with full `HEAD`/`GET`, `Content-Length`, `Content-Range`, and `Accept-Ranges: bytes` backed by a thread-safe 1 MB aligned LRU block cache (max 48 MB, cleared on file switch/player close).
- **Android TV (`VlcPlayerScreen.kt`, `DvdDiscHomeScreen.kt`):** Tapping a `DVD ISO` always opens `DvdDiscHomeScreen` (with `Play All`, individual episode PGCs, `Extras & Promos`, and `Open Original Animated DVD Menu (VLC)`). Native `libdvdnav` menu playback uses `--network-caching=1500 --aout=android_audiotrack --dvdnav-menu`, keeps SPU enabled, and routes `DPAD` / `MENU` / `BACK` (`navigate(5)` popup with root menu fallback).
- **iOS (`DvdIfoParser.swift`, `DvdDiscHomeView.swift`, `LocalStreamProxy.swift`, `VideoPlayerView.swift`):** Tapping a `DVD ISO` always opens `DvdDiscHomeView` (`Play All`, individual episodes matched with TVMaze when season/Disc 1 is known, `Extras & Promos`). Both platforms parse big-endian `VTS_XX_0.IFO` tables (via `DvdIfoParser.swift`/`DvdIfoParser.kt` + UDF 1.02/ISO 9660 reader), deduplicate/classify PGCs (`<15s` skipped, `isPlayAll` detected), and stream isolated per-PGC virtual VOBs at `/iso/<fileId>/vts/<vtsNum>/pgc/<pgcIndex>.vob` with exact `Content-Length`/`Range`, `knownDuration`, single-mode seeking (`jumpBackward`/`jumpForward` on iOS, `time` only on Android, `position` fallback only when VLC length `<= 0`), and a `1.5s` seek UI lock.
