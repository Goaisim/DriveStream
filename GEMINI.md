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

- **Detection & Parsing:** Both `DriveService.swift`/`DriveService.kt` carry full `parentFolderNames` (immediate parent → root) and include `.iso` files (case-insensitive suffix or `application/x-iso9660-image`, plus `application/octet-stream`/`application/x-cd-image` when filename ends with `.iso`). `TMDBService.swift`/`MetadataService.kt` classify TV Series Disc ISOs, walk up non-generic ancestor folders when filenames only carry tags like `Season 17 DVD Part 1.iso`, block generic/`media=movie` queries for TV discs, auto-heal stale mismatched non-manual cache entries, and label cards `S17 • Disc 1 • DVD ISO`.
- **Block-Cached Streaming Proxy:** `LocalStreamProxy.swift` and `LocalStreamProxy.kt` serve `/stream/<fileId>.iso` (`Content-Type: application/x-iso9660-image`), `/stream/<fileId>`, `/stream?fileId=<fileId>`, `/iso/<fileId>/vts/<vtsNum>/pgc/<pgcIndex>.vob`, and `/iso/<fileId>/menu/<vtsNum>/<menuPgcIndex>.vob` (`0` = `VIDEO_TS.VOB`, `>0` = `VTS_XX_0.VOB`) with full `HEAD`/`GET`, `Content-Length`, `Content-Range`, and `Accept-Ranges: bytes` backed by a thread-safe 1 MB aligned LRU block cache (max 48 MB, cleared on file switch/player close).
- **Virtual DVD Start Menu & IFO Parser:** `DvdIfoParser.swift`/`DvdIfoParser.kt` parse `VTS_XX_0.IFO` title PGCs, `VIDEO_TS.IFO` `TT_SRPT`/`VMGM_PGCI_UT`, `VTS_XX_0.IFO` `VTSM_PGCI_UT`, and MPEG-2 PCI NAV pack button hitboxes (`btn_ns`, `BTN_IT`, and direct `LinkPGCN`/`LinkCN`/`JumpTT`/`JumpVTS_TT`/`JumpSS`/`CallSS` VM commands). `DvdMenuPlayerView.swift` (iOS, with optional `dvd_open_to_start_menu` toggle) and `VirtualDvdMenuOverlay` in `DvdDiscHomeScreen.kt` (Android TV fallback alongside native `libdvdnav`) stream looping menu VOBs with aspect-fit hitboxes and a quick-bar (`Play All`, `Ep 1..N`, `Extras`, menu switcher).
- **Android TV (`VlcPlayerScreen.kt`, `DvdDiscHomeScreen.kt`):** Tapping a `DVD ISO` always opens `DvdDiscHomeScreen` (with `Play All`, individual episode PGCs, `Extras & Promos`, `Open Original Animated DVD Menu (VLC)`, and `Virtual DVD Menu`). Native `libdvdnav` menu playback uses `--network-caching=1500 --aout=android_audiotrack --dvdnav-menu`, keeps SPU enabled, and routes `DPAD` / `MENU` / `BACK` (`navigate(5)` popup with root menu fallback).
- **iOS Lifecycle (`project.yml`, `VideoPlayerView.swift`, `DvdMenuPlayerView.swift`):** `UIBackgroundModes` (`audio`) is removed; both players pause, mute, save progress, and deactivate `AVAudioSession` on background/resign/interruption, and run full main-thread teardown on dismiss/disappear/deinit.
