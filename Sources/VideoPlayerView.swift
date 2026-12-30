import AVFoundation
import AVKit
import MobileVLCKit
import SwiftUI
import UIKit

struct PlayerEpisode: Identifiable, Hashable {
    let id: String
    let title: String
    let shortTitle: String
    let subtitle: String?
    let episodeCode: String?
    let stillURL: URL?
    let prefersVLC: Bool
    var isIso: Bool = false
    var customStreamURL: URL? = nil
    var knownDuration: TimeInterval? = nil
    var dvdChapters: [DvdChapter] = []
    var dvdAudioStreams: [DvdAudioStream] = []
    var isPgcVirtualStream: Bool = false
}

struct PlaybackProgress: Codable, Hashable {
    let fileId: String
    let position: TimeInterval
    let duration: TimeInterval
    let updatedAt: Date

    var fraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    var isInProgress: Bool {
        position >= 5 && (duration <= 0 || fraction < 0.95)
    }
}

@MainActor
final class PlaybackStore: ObservableObject {
    static let shared = PlaybackStore()

    private let keyPrefix = "playback_progress_"
    private let indexKey = "playback_progress_ids"

    @Published private(set) var progressByFileId: [String: PlaybackProgress] = [:]

    private init() {
        loadAll()
    }

    func progress(for fileId: String) -> PlaybackProgress? {
        progressByFileId[fileId]
    }

    func save(fileId: String, position: TimeInterval, duration: TimeInterval) {
        guard position.isFinite, position >= 0 else { return }
        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        let entry = PlaybackProgress(
            fileId: fileId,
            position: position,
            duration: safeDuration,
            updatedAt: Date()
        )
        progressByFileId[fileId] = entry

        if let data = try? JSONEncoder().encode(entry) {
            UserDefaults.standard.set(data, forKey: keyPrefix + fileId)
        }
        var ids = Set(UserDefaults.standard.stringArray(forKey: indexKey) ?? [])
        ids.insert(fileId)
        UserDefaults.standard.set(Array(ids), forKey: indexKey)
    }

    func clearProgress(for fileId: String) {
        progressByFileId.removeValue(forKey: fileId)
        UserDefaults.standard.removeObject(forKey: keyPrefix + fileId)
        var ids = Set(UserDefaults.standard.stringArray(forKey: indexKey) ?? [])
        ids.remove(fileId)
        UserDefaults.standard.set(Array(ids), forKey: indexKey)
    }

    @discardableResult
    func applySyncedEntries(_ merged: [String: PlaybackProgress]) -> Bool {
        var changed = false
        let encoder = JSONEncoder()
        var ids = Set(UserDefaults.standard.stringArray(forKey: indexKey) ?? [])

        for (fileId, entry) in merged {
            if let existing = progressByFileId[fileId],
               abs(existing.updatedAt.timeIntervalSince1970 - entry.updatedAt.timeIntervalSince1970) <= 0.002,
               abs(existing.position - entry.position) <= 0.01,
               abs(existing.duration - entry.duration) <= 0.01 {
                continue
            }
            changed = true
            progressByFileId[fileId] = entry
            ids.insert(fileId)
            if let data = try? encoder.encode(entry) {
                UserDefaults.standard.set(data, forKey: keyPrefix + fileId)
            }
        }

        if changed {
            UserDefaults.standard.set(Array(ids), forKey: indexKey)
        }
        return changed
    }

    private func loadAll() {
        let ids = UserDefaults.standard.stringArray(forKey: indexKey) ?? []
        var loaded: [String: PlaybackProgress] = [:]
        for id in ids {
            if let data = UserDefaults.standard.data(forKey: keyPrefix + id),
               let entry = try? JSONDecoder().decode(PlaybackProgress.self, from: data) {
                loaded[id] = entry
            }
        }
        progressByFileId = loaded
    }
}

enum PlaybackEngine {
    case vlc
    case avPlayer(AVURLAsset)
}

struct VideoPlayerView: View {
    let episodes: [PlayerEpisode]
    let initialEpisode: PlayerEpisode
    let engine: PlaybackEngine
    var persistProgress: Bool = true
    var clearProxyOnClose: Bool = true

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        switch engine {
        case .vlc:
            VLCPlayerContainerView(
                episodes: episodes,
                initialEpisode: initialEpisode,
                clearProxyOnClose: clearProxyOnClose
            ) {
                dismiss()
            }
        case .avPlayer(let asset):
            ZStack(alignment: .topLeading) {
                Color.black.ignoresSafeArea()
                AVPlayerViewControllerWrapper(
                    fileId: initialEpisode.id,
                    asset: asset,
                    persistProgress: persistProgress
                )
                    .ignoresSafeArea()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 28))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.6))
                        .padding(16)
                }
                .accessibilityLabel("Close player")
            }
            .statusBarHidden(true)
        }
    }
}

// MARK: - Non-Interactive Video Surface

private final class NonInteractiveVideoSurfaceView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        subview.isUserInteractionEnabled = false
    }

    private func configure() {
        isUserInteractionEnabled = false
        backgroundColor = .black
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }
}

// MARK: - MobileVLCKit ViewModel & Player

private struct VLCTrackOption: Identifiable, Hashable {
    let id: Int32
    let name: String
}

private struct VLCTitleItem: Identifiable, Hashable {
    let id: Int
    let name: String
    let durationMs: Int64
    let isMenu: Bool
}

private struct VLCChapterItem: Identifiable, Hashable {
    let id: Int
    let name: String
    let timeOffsetMs: Int64
    let durationMs: Int64
}

@MainActor
private final class VLCPlayerViewModel: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()
    let videoSurfaceView = NonInteractiveVideoSurfaceView()

    @Published var episodes: [PlayerEpisode]
    @Published var currentEpisode: PlayerEpisode
    @Published var isLoading = true
    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var audioTracks: [VLCTrackOption] = []
    @Published var subtitleTracks: [VLCTrackOption] = []
    @Published var currentAudioTrackIndex: Int32 = -1
    @Published var currentSubtitleTrackIndex: Int32 = -1
    @Published var vlcStateString = "Initializing…"
    @Published var errorMessage: String?

    @Published var isScanningIso = false
    @Published var isoTitles: [IsoTitleSet] = []
    @Published var selectedIsoTitleVts: Int?
    @Published var vlcTitles: [VLCTitleItem] = []
    @Published var vlcChapters: [VLCChapterItem] = []
    @Published var currentVlcTitleIndex: Int = -1
    @Published var currentVlcChapterIndex: Int = -1
    @Published var shouldAutoOpenDiscDrawer = false

    private var didStartPlayback = false
    private var didAttemptResume = false
    private var didApplyInitialSubtitleSetting = false
    private var userToggledSubtitles = false
    private var didStop = false
    private var isBackgrounded = false
    private var didTriggerIsoVobFallback = false
    private var pendingDirectIsoError = false
    private var isoScanTask: Task<Void, Never>?
    private var lastSavedAt: Date = .distantPast
    private var seekIgnoreUntil: Date = .distantPast
    private var vlcLengthMs: Int32 = 0
    private let clearProxyOnClose: Bool
    private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []

    var isNativeMenuIso: Bool {
        currentEpisode.isIso && !currentEpisode.isPgcVirtualStream
    }

    var currentEpisodeIndex: Int? {
        episodes.firstIndex(where: { $0.id == currentEpisode.id })
    }

    var hasPreviousEpisode: Bool {
        guard let idx = currentEpisodeIndex else { return false }
        return idx > 0
    }

    var hasNextEpisode: Bool {
        guard let idx = currentEpisodeIndex else { return false }
        return idx + 1 < episodes.count
    }

    var selectableSubtitles: [VLCTrackOption] {
        subtitleTracks.filter { $0.id != -1 }
    }

    var hasActiveSubtitles: Bool {
        currentSubtitleTrackIndex != -1
    }

    init(episodes: [PlayerEpisode], initialEpisode: PlayerEpisode, clearProxyOnClose: Bool = true) {
        self.episodes = episodes.isEmpty ? [initialEpisode] : episodes
        self.currentEpisode = initialEpisode
        self.clearProxyOnClose = clearProxyOnClose
        self.duration = initialEpisode.knownDuration ?? 0
        super.init()
        player.drawable = videoSurfaceView
        player.delegate = self
        installLifecycleObservers()
    }

    deinit {
        let tokens = lifecycleObservers
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func installLifecycleObservers() {
        let nc = NotificationCenter.default
        lifecycleObservers.append(
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleBackgroundTransition() }
            }
        )
        lifecycleObservers.append(
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleBackgroundTransition() }
            }
        )
        lifecycleObservers.append(
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if raw == AVAudioSession.InterruptionType.began.rawValue {
                    Task { @MainActor in self?.handleBackgroundTransition() }
                }
            }
        )
    }

    private func removeLifecycleObservers() {
        let nc = NotificationCenter.default
        for token in lifecycleObservers {
            nc.removeObserver(token)
        }
        lifecycleObservers.removeAll()
    }

    func handleBackgroundTransition() {
        guard !didStop else { return }
        isBackgrounded = true
        saveProgress(force: true)
        SyncManager.shared.scheduleSyncAfterChange()
        player.pause()
        player.audio?.isMuted = true
        isPlaying = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func handleForegroundActive() {
        guard !didStop else { return }
        isBackgrounded = false
        player.audio?.isMuted = false
    }

    func startPlayback() async {
        guard !didStartPlayback else { return }
        didStartPlayback = true
        didStop = false
        vlcLengthMs = 0
        duration = currentEpisode.knownDuration ?? 0

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Proceed if audio session setup fails on simulator
        }

        vlcStateString = "Refreshing Google auth…"
        do {
            _ = try await AuthManager.shared.validAccessToken()
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
            return
        }

        vlcStateString = "Starting proxy :8765…"
        let port = await LocalStreamProxy.shared.ensureReady()
        let proxyURL: URL?
        if let customURL = currentEpisode.customStreamURL {
            proxyURL = customURL
        } else {
            proxyURL = LocalStreamProxy.shared.streamURL(
                for: currentEpisode.id,
                isIso: currentEpisode.isIso,
                port: port
            )
        }
        guard let proxyURL else {
            isLoading = false
            errorMessage = "Could not construct stream URL."
            return
        }

        if isNativeMenuIso {
            let fileId = currentEpisode.id
            isoScanTask?.cancel()
            isScanningIso = true
            isoTitles = []
            selectedIsoTitleVts = nil
            vlcTitles = []
            vlcChapters = []
            didTriggerIsoVobFallback = false
            pendingDirectIsoError = false
            isoScanTask = Task { [weak self] in
                await self?.scanIsoStructure(fileId: fileId, port: port)
            }
        }

        let media = VLCMedia(url: proxyURL)
        media.addOptions(["network-caching": 1500])
        player.drawable = videoSurfaceView
        player.delegate = self
        player.media = media
        vlcStateString = isNativeMenuIso ? "Opening DVD ISO…" : "Opening stream…"
        player.play()
    }

    private func scanIsoStructure(fileId: String, port: Int) async {
        do {
            let found = try await LocalStreamProxy.shared.scanIsoTitles(fileId: fileId)
            guard !Task.isCancelled, !didStop, currentEpisode.id == fileId else { return }
            isScanningIso = false
            isoTitles = found
            refreshVlcDiscInfo()

            if player.numberOfTitles > 0 {
                return
            }

            // Official prebuilt MobileVLCKit 3.6.0 lacks libdvdread/libdvdnav; fall back to virtual VOB streaming.
            if let first = found.first, !didTriggerIsoVobFallback, selectedIsoTitleVts == nil {
                playVirtualVobTitle(first, port: port, openDrawer: true)
            } else if pendingDirectIsoError {
                isLoading = false
                errorMessage = "Could not open DVD ISO or locate VIDEO_TS title VOBs."
            }
        } catch {
            guard !Task.isCancelled, !didStop, currentEpisode.id == fileId else { return }
            isScanningIso = false
            if pendingDirectIsoError {
                isLoading = false
                errorMessage = error.localizedDescription
            }
        }
    }

    func playVirtualVobTitle(_ title: IsoTitleSet, port: Int = Int(LocalStreamProxy.port), openDrawer: Bool = false) {
        guard let vobURL = LocalStreamProxy.shared.virtualVobURL(
            for: currentEpisode.id,
            vtsNumber: title.vtsNumber,
            port: port
        ) else {
            errorMessage = "Could not construct virtual VOB stream URL."
            return
        }

        didTriggerIsoVobFallback = true
        pendingDirectIsoError = false
        selectedIsoTitleVts = title.vtsNumber
        isLoading = true
        isPlaying = false
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
        currentAudioTrackIndex = -1
        currentSubtitleTrackIndex = -1
        didAttemptResume = false
        didApplyInitialSubtitleSetting = false
        userToggledSubtitles = false
        errorMessage = nil
        seekIgnoreUntil = .distantPast
        vlcStateString = "Opening DVD \(title.displayName)…"

        player.delegate = nil
        player.stop()
        let media = VLCMedia(url: vobURL)
        media.addOptions(["network-caching": 1500])
        player.drawable = videoSurfaceView
        player.delegate = self
        player.media = media
        player.play()

        if openDrawer {
            shouldAutoOpenDiscDrawer = true
        }
    }

    func performDvdNav(_ action: VLCMediaPlaybackNavigationAction) {
        player.perform(action)
    }

    func openDvdRootMenu() {
        if player.numberOfTitles > 0 {
            let menuIdx = vlcTitles.first(where: \.isMenu)?.id ?? 0
            player.currentTitleIndex = Int32(menuIdx)
            refreshVlcDiscInfo()
        } else {
            shouldAutoOpenDiscDrawer = true
        }
    }

    func selectVlcTitle(_ index: Int) {
        player.currentTitleIndex = Int32(index)
        refreshVlcDiscInfo()
    }

    func selectVlcChapter(_ index: Int) {
        player.currentChapterIndex = Int32(index)
        refreshVlcDiscInfo()
    }

    func refreshVlcDiscInfo() {
        guard currentEpisode.isIso else { return }
        let titleCount = Int(player.numberOfTitles)
        guard titleCount > 0 else {
            vlcTitles = []
            vlcChapters = []
            currentVlcTitleIndex = -1
            currentVlcChapterIndex = -1
            return
        }

        let rawTitles = (player.titleDescriptions as? [[AnyHashable: Any]]) ?? []
        vlcTitles = rawTitles.enumerated().map { idx, dict in
            let isMenu = (dict[VLCTitleDescriptionIsMenu] as? NSNumber)?.boolValue ?? false
            let durMs = (dict[VLCTitleDescriptionDuration] as? NSNumber)?.int64Value ?? 0
            let rawName = (dict[VLCTitleDescriptionName] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty
                ? (isMenu ? "Menu \(idx)" : String(format: "Title %02d", idx))
                : rawName
            return VLCTitleItem(id: idx, name: name, durationMs: durMs, isMenu: isMenu)
        }

        let curTitle = Int(player.currentTitleIndex)
        currentVlcTitleIndex = (curTitle >= 0 && curTitle < titleCount) ? curTitle : -1
        currentVlcChapterIndex = Int(player.currentChapterIndex)

        if currentVlcTitleIndex >= 0 {
            let rawChapters = (player.chapterDescriptions(ofTitle: Int32(currentVlcTitleIndex)) as? [[AnyHashable: Any]]) ?? []
            vlcChapters = rawChapters.enumerated().map { idx, dict in
                let rawName = (dict[VLCChapterDescriptionName] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let name = rawName.isEmpty ? String(format: "Chapter %02d", idx + 1) : rawName
                let offset = (dict[VLCChapterDescriptionTimeOffset] as? NSNumber)?.int64Value ?? 0
                let dur = (dict[VLCChapterDescriptionDuration] as? NSNumber)?.int64Value ?? 0
                return VLCChapterItem(id: idx, name: name, timeOffsetMs: offset, durationMs: dur)
            }
        } else {
            vlcChapters = []
        }
    }

    func switchToPreviousEpisode() {
        guard let idx = currentEpisodeIndex, idx > 0 else { return }
        switchToEpisode(episodes[idx - 1])
    }

    func switchToNextEpisode() {
        guard let idx = currentEpisodeIndex, idx + 1 < episodes.count else { return }
        switchToEpisode(episodes[idx + 1])
    }

    func switchToEpisode(_ episode: PlayerEpisode) {
        guard episode.id != currentEpisode.id else { return }

        saveProgress(force: true)
        isoScanTask?.cancel()
        isoScanTask = nil
        let sameDisc = currentEpisode.isPgcVirtualStream && episode.isPgcVirtualStream &&
            currentEpisode.id.components(separatedBy: "#").first == episode.id.components(separatedBy: "#").first
        if !sameDisc {
            LocalStreamProxy.shared.clearCache()
        }
        player.delegate = nil
        player.stop()

        currentEpisode = episode
        didStartPlayback = false
        didAttemptResume = false
        didApplyInitialSubtitleSetting = false
        userToggledSubtitles = false
        didTriggerIsoVobFallback = false
        pendingDirectIsoError = false
        isScanningIso = false
        isoTitles = []
        selectedIsoTitleVts = nil
        vlcTitles = []
        vlcChapters = []
        currentVlcTitleIndex = -1
        currentVlcChapterIndex = -1
        isLoading = true
        isPlaying = false
        currentTime = 0
        vlcLengthMs = 0
        duration = episode.knownDuration ?? 0
        audioTracks = []
        subtitleTracks = []
        currentAudioTrackIndex = -1
        currentSubtitleTrackIndex = -1
        errorMessage = nil
        seekIgnoreUntil = .distantPast
        vlcStateString = "Switching episode…"

        Task { [weak self] in
            await self?.startPlayback()
        }
    }

    func togglePlayPause() {
        if player.isPlaying {
            player.pause()
        } else {
            try? AVAudioSession.sharedInstance().setActive(true)
            player.audio?.isMuted = false
            player.play()
        }
        isPlaying = player.isPlaying
    }

    func skip(seconds: Double) {
        let upper = duration > 0 ? duration : max(currentTime + seconds, currentTime)
        let target = min(max(currentTime + seconds, 0), upper)
        seekIgnoreUntil = Date().addingTimeInterval(1.5)
        currentTime = target

        // Use relative jump API on MobileVLCKit; never combine player.position and player.time.
        let delta = Int32(max(abs(seconds).rounded(), 1))
        if seconds < 0 {
            player.jumpBackward(delta)
        } else {
            player.jumpForward(delta)
        }
    }

    func seek(to targetSeconds: TimeInterval) {
        guard targetSeconds.isFinite else { return }
        let upperBound = duration > 0 ? duration : max(targetSeconds, currentTime)
        let target = min(max(targetSeconds, 0), upperBound)

        seekIgnoreUntil = Date().addingTimeInterval(1.5)
        currentTime = target

        // Never set BOTH player.position and player.time simultaneously on MPEG-2 VOB streams.
        if vlcLengthMs > 0 {
            let targetMs = Int32(min(target * 1000.0, Double(Int32.max - 1)))
            player.time = VLCTime(int: targetMs)
        } else if duration > 0 {
            player.position = Float(min(max(target / duration, 0), 1))
        }
    }

    func selectAudioTrack(_ index: Int32) {
        player.currentAudioTrackIndex = index
        currentAudioTrackIndex = index
    }

    func selectSubtitleTrack(_ index: Int32) {
        userToggledSubtitles = true
        player.currentVideoSubTitleIndex = index
        currentSubtitleTrackIndex = index
    }

    func disableSubtitles() {
        userToggledSubtitles = true
        player.currentVideoSubTitleIndex = -1
        currentSubtitleTrackIndex = -1
    }

    func refreshTracks() {
        let aNames = player.audioTrackNames.compactMap { $0 as? String }
        let aIndexes = player.audioTrackIndexes.compactMap { ($0 as? NSNumber)?.int32Value }
        let dvdStreams = currentEpisode.dvdAudioStreams
        var streamOrd = 0
        audioTracks = zip(aIndexes, aNames).map { id, rawName in
            if id != -1 && streamOrd < dvdStreams.count {
                let ifoLabel = dvdStreams[streamOrd].displayLabel
                streamOrd += 1
                let combined = rawName.isEmpty || rawName.lowercased().hasPrefix("track ")
                    ? ifoLabel
                    : "\(ifoLabel) • \(rawName)"
                return VLCTrackOption(id: id, name: combined)
            }
            return VLCTrackOption(id: id, name: rawName)
        }
        currentAudioTrackIndex = player.currentAudioTrackIndex

        let sNames = player.videoSubTitlesNames.compactMap { $0 as? String }
        let sIndexes = player.videoSubTitlesIndexes.compactMap { ($0 as? NSNumber)?.int32Value }
        subtitleTracks = zip(sIndexes, sNames).map { VLCTrackOption(id: $0.0, name: $0.1) }

        let keepMenuSpu = isNativeMenuIso && selectedIsoTitleVts == nil
        if !userToggledSubtitles && !keepMenuSpu {
            if player.currentVideoSubTitleIndex != -1 {
                player.currentVideoSubTitleIndex = -1
            }
            currentSubtitleTrackIndex = -1
        } else {
            currentSubtitleTrackIndex = player.currentVideoSubTitleIndex
        }
    }

    func stopAndSave() {
        guard !didStop else { return }
        didStop = true
        removeLifecycleObservers()
        isoScanTask?.cancel()
        isoScanTask = nil
        saveProgress(force: true)
        SyncManager.shared.scheduleSyncAfterChange()
        player.delegate = nil
        player.pause()
        player.stop()
        player.drawable = nil
        player.media = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if clearProxyOnClose {
            LocalStreamProxy.shared.clearCache()
        }
    }

    private func applyInitialSubtitleOffIfNeeded() {
        let keepMenuSpu = isNativeMenuIso && selectedIsoTitleVts == nil
        guard !didApplyInitialSubtitleSetting, !userToggledSubtitles, !keepMenuSpu else { return }
        didApplyInitialSubtitleSetting = true
        player.currentVideoSubTitleIndex = -1
        currentSubtitleTrackIndex = -1
    }

    private func syncTimeState() {
        if Date() >= seekIgnoreUntil {
            let timeMs = max(player.time.intValue, 0)
            currentTime = Double(timeMs) / 1000.0
        }

        let lengthMs = max(player.media?.length.intValue ?? 0, 0)
        vlcLengthMs = lengthMs
        let vlcSec = Double(lengthMs) / 1000.0
        if let known = currentEpisode.knownDuration, known > 0 {
            if lengthMs <= 0 || (currentEpisode.isPgcVirtualStream && abs(vlcSec - known) > known * 0.12) {
                duration = known
            } else {
                duration = vlcSec
            }
        } else if lengthMs > 0 {
            duration = vlcSec
        }
    }

    private func attemptResumeIfNeeded() {
        guard !didAttemptResume, !isNativeMenuIso, duration > 0 else { return }
        didAttemptResume = true
        if let saved = PlaybackStore.shared.progress(for: currentEpisode.id),
           saved.position > 1,
           saved.position / duration < 0.95 {
            seek(to: saved.position)
        }
    }

    private func saveProgress(force: Bool) {
        guard currentTime > 0 || force else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastSavedAt) < 5 {
            return
        }
        lastSavedAt = now
        PlaybackStore.shared.save(fileId: currentEpisode.id, position: currentTime, duration: duration)
    }

    private func stateLabel(for state: VLCMediaPlayerState) -> String {
        switch state {
        case .stopped: return "VLC: Stopped"
        case .opening: return "VLC: Opening"
        case .buffering: return "VLC: Buffering"
        case .ended: return "VLC: Ended"
        case .error: return "VLC: Error"
        case .playing: return "VLC: Playing"
        case .paused: return "VLC: Paused"
        @unknown default: return "VLC: Unknown"
        }
    }

    // MARK: - VLCMediaPlayerDelegate

    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let state = self.player.state
            self.vlcStateString = self.stateLabel(for: state)
            self.isPlaying = self.player.isPlaying

            if state == .playing || state == .paused {
                if state == .playing && self.isBackgrounded {
                    self.player.pause()
                    self.player.audio?.isMuted = true
                    self.isPlaying = false
                    return
                }
                self.isLoading = false
                self.applyInitialSubtitleOffIfNeeded()
                self.syncTimeState()
                self.refreshTracks()
                self.refreshVlcDiscInfo()
                self.attemptResumeIfNeeded()
                if state == .paused {
                    self.saveProgress(force: true)
                    SyncManager.shared.scheduleSyncAfterChange()
                }
            } else if state == .error {
                if self.isNativeMenuIso && !self.didTriggerIsoVobFallback && self.selectedIsoTitleVts == nil {
                    if self.isScanningIso {
                        self.pendingDirectIsoError = true
                        self.vlcStateString = "Scanning DVD VIDEO_TS titles…"
                    } else if let first = self.isoTitles.first {
                        self.playVirtualVobTitle(first, openDrawer: true)
                    } else {
                        self.isLoading = false
                        self.errorMessage = "MobileVLCKit could not open DVD ISO (\(LocalStreamProxy.shared.lastStatus))."
                    }
                } else {
                    self.isLoading = false
                    self.errorMessage = "MobileVLCKit could not open stream (\(LocalStreamProxy.shared.lastStatus))."
                }
            } else if state == .ended {
                self.isLoading = false
                self.saveProgress(force: true)
                SyncManager.shared.scheduleSyncAfterChange()
            }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.player.isPlaying || self.player.time.intValue > 0 {
                self.isLoading = false
                self.isPlaying = true
                self.applyInitialSubtitleOffIfNeeded()
                self.syncTimeState()
            }
            if self.audioTracks.isEmpty || self.subtitleTracks.isEmpty {
                self.refreshTracks()
            }
            if self.isNativeMenuIso && self.vlcTitles.isEmpty {
                self.refreshVlcDiscInfo()
            }
            self.attemptResumeIfNeeded()
            self.saveProgress(force: false)
        }
    }
}

private struct VLCVideoSurfaceView: UIViewRepresentable {
    let surfaceView: NonInteractiveVideoSurfaceView

    func makeUIView(context: Context) -> NonInteractiveVideoSurfaceView {
        surfaceView
    }

    func updateUIView(_ uiView: NonInteractiveVideoSurfaceView, context: Context) {}
}

private struct VLCPlayerContainerView: View {
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var viewModel: VLCPlayerViewModel
    @ObservedObject private var proxy = LocalStreamProxy.shared

    @State private var showControls = true
    @State private var isScrubbing = false
    @State private var scrubPosition: TimeInterval = 0
    @State private var isLandscape = false
    @State private var showEpisodeDrawer = false
    @State private var showDiscTitlesDrawer = false
    @State private var showDvdRemote = false
    @State private var showSubtitleDialog = false
    @State private var doubleTapFeedback: String?
    @State private var hideTask: Task<Void, Never>?

    init(episodes: [PlayerEpisode], initialEpisode: PlayerEpisode, clearProxyOnClose: Bool = true, onClose: @escaping () -> Void) {
        self.onClose = onClose
        _viewModel = StateObject(wrappedValue: VLCPlayerViewModel(
            episodes: episodes,
            initialEpisode: initialEpisode,
            clearProxyOnClose: clearProxyOnClose
        ))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VLCVideoSurfaceView(surfaceView: viewModel.videoSurfaceView)
                .ignoresSafeArea()

            // Full-screen transparent touch layer above VLC surface and below controls
            HStack(spacing: 0) {
                Color.white.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        performDoubleTapSkip(-10)
                    }
                    .onTapGesture(count: 1) {
                        toggleControlsVisibility()
                    }

                Color.white.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        performDoubleTapSkip(10)
                    }
                    .onTapGesture(count: 1) {
                        toggleControlsVisibility()
                    }
            }
            .ignoresSafeArea()

            if let doubleTapFeedback {
                Text(doubleTapFeedback)
                    .font(.headline.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.75))
                    .clipShape(Capsule())
                    .allowsHitTesting(false)
            }

            if viewModel.isLoading && viewModel.errorMessage == nil {
                VStack(spacing: 12) {
                    ProgressView()
                        .scaleEffect(1.3)
                        .tint(.white)
                    Text(viewModel.vlcStateString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.white)
                    Text(proxy.lastStatus)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .background(.black.opacity(0.7))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 24)
                .allowsHitTesting(false)
            }

            if let error = viewModel.errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.yellow)
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Button("Close", action: closePlayer)
                        .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(.horizontal, 24)
            }

            if showControls {
                controlsOverlay
                    .transition(.opacity)
            }

            if viewModel.isNativeMenuIso && showDvdRemote {
                dvdRemoteOverlay
                    .transition(.scale.combined(with: .opacity))
            }

            if showDiscTitlesDrawer {
                discTitlesDrawerOverlay
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if showEpisodeDrawer {
                episodeDrawerOverlay
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .statusBarHidden(true)
        .confirmationDialog("Subtitles", isPresented: $showSubtitleDialog, titleVisibility: .visible) {
            Button("Off") {
                viewModel.disableSubtitles()
                scheduleAutoHide()
            }
            ForEach(viewModel.selectableSubtitles) { track in
                Button(track.id == viewModel.currentSubtitleTrackIndex ? "✓ \(track.name)" : track.name) {
                    viewModel.selectSubtitleTrack(track.id)
                    scheduleAutoHide()
                }
            }
            Button("Cancel", role: .cancel) {
                scheduleAutoHide()
            }
        }
        .onChange(of: showEpisodeDrawer) { _, isOpen in
            if isOpen {
                cancelAutoHide()
            } else {
                scheduleAutoHide()
            }
        }
        .onChange(of: showDiscTitlesDrawer) { _, isOpen in
            if isOpen {
                viewModel.refreshVlcDiscInfo()
                cancelAutoHide()
            } else {
                scheduleAutoHide()
            }
        }
        .onChange(of: showDvdRemote) { _, isOpen in
            if isOpen {
                cancelAutoHide()
            } else {
                scheduleAutoHide()
            }
        }
        .onChange(of: viewModel.shouldAutoOpenDiscDrawer) { _, shouldOpen in
            if shouldOpen {
                viewModel.shouldAutoOpenDiscDrawer = false
                withAnimation(.easeInOut(duration: 0.22)) {
                    showDiscTitlesDrawer = true
                    showControls = true
                }
            }
        }
        .onChange(of: showSubtitleDialog) { _, isOpen in
            if isOpen {
                cancelAutoHide()
            } else {
                scheduleAutoHide()
            }
        }
        .task {
            scheduleAutoHide()
            await viewModel.startPlayback()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background, .inactive:
                viewModel.handleBackgroundTransition()
            case .active:
                viewModel.handleForegroundActive()
            @unknown default:
                break
            }
        }
        .onDisappear {
            cancelAutoHide()
            viewModel.stopAndSave()
            resetOrientation()
        }
    }

    private var controlsOverlay: some View {
        VStack {
            // Top bar
            HStack(spacing: 10) {
                Button(action: closePlayer) {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.55))
                        .clipShape(Circle())
                }

                Text(viewModel.currentEpisode.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer()

                if viewModel.isNativeMenuIso {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showDvdRemote.toggle()
                        }
                    } label: {
                        Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                            .font(.subheadline)
                            .foregroundStyle(Color.white)
                            .padding(10)
                            .background(showDvdRemote ? Color.orange : Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                    .accessibilityLabel("DVD Remote")

                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            showDiscTitlesDrawer.toggle()
                        }
                    } label: {
                        Image(systemName: "opticaldisc")
                            .font(.subheadline)
                            .foregroundStyle(Color.white)
                            .padding(10)
                            .background(showDiscTitlesDrawer ? Color.orange : Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                    .accessibilityLabel("Disc Titles")
                }

                if viewModel.episodes.count > 1 || viewModel.currentEpisode.dvdChapters.count > 1 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            showEpisodeDrawer.toggle()
                        }
                    } label: {
                        Image(systemName: viewModel.currentEpisode.isPgcVirtualStream ? "opticaldisc" : "list.and.film")
                            .font(.subheadline)
                            .foregroundStyle(Color.white)
                            .padding(10)
                            .background(showEpisodeDrawer ? Color.blue : Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                    .accessibilityLabel(viewModel.currentEpisode.isPgcVirtualStream ? "Disc Episodes" : "Episodes")
                }

                if !viewModel.audioTracks.isEmpty {
                    Menu {
                        ForEach(viewModel.audioTracks) { track in
                            Button {
                                viewModel.selectAudioTrack(track.id)
                                scheduleAutoHide()
                            } label: {
                                if track.id == viewModel.currentAudioTrackIndex {
                                    Label(track.name, systemImage: "checkmark")
                                } else {
                                    Text(track.name)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                }

                if !viewModel.selectableSubtitles.isEmpty {
                    Button {
                        handleCCTap()
                    } label: {
                        Image(systemName: viewModel.hasActiveSubtitles ? "captions.bubble.fill" : "captions.bubble")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(viewModel.hasActiveSubtitles ? Color.blue : .black.opacity(0.55))
                            .clipShape(Circle())
                    }
                    .contextMenu {
                        Button("Off") {
                            viewModel.disableSubtitles()
                            scheduleAutoHide()
                        }
                        ForEach(viewModel.selectableSubtitles) { track in
                            Button {
                                viewModel.selectSubtitleTrack(track.id)
                                scheduleAutoHide()
                            } label: {
                                if track.id == viewModel.currentSubtitleTrackIndex {
                                    Label(track.name, systemImage: "checkmark")
                                } else {
                                    Text(track.name)
                                }
                            }
                        }
                    }
                }

                Button(action: toggleLandscape) {
                    Image(systemName: isLandscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.55))
                        .clipShape(Circle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            Spacer()

            // Center playback controls
            HStack(spacing: 26) {
                if viewModel.episodes.count > 1 {
                    Button {
                        viewModel.switchToPreviousEpisode()
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(viewModel.hasPreviousEpisode ? .white : .white.opacity(0.35))
                            .padding(12)
                            .background(.black.opacity(0.45))
                            .clipShape(Circle())
                    }
                    .disabled(!viewModel.hasPreviousEpisode)
                }

                Button {
                    viewModel.skip(seconds: -10)
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(14)
                        .background(.black.opacity(0.45))
                        .clipShape(Circle())
                }

                Button {
                    viewModel.togglePlayPause()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 36, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(20)
                        .background(.black.opacity(0.55))
                        .clipShape(Circle())
                }

                Button {
                    viewModel.skip(seconds: 10)
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(14)
                        .background(.black.opacity(0.45))
                        .clipShape(Circle())
                }

                if viewModel.episodes.count > 1 {
                    Button {
                        viewModel.switchToNextEpisode()
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(viewModel.hasNextEpisode ? .white : .white.opacity(0.35))
                            .padding(12)
                            .background(.black.opacity(0.45))
                            .clipShape(Circle())
                    }
                    .disabled(!viewModel.hasNextEpisode)
                }
            }

            Spacer()

            // Bottom scrubber & timestamps
            VStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: { isScrubbing ? scrubPosition : viewModel.currentTime },
                        set: { newValue in
                            scrubPosition = newValue
                        }
                    ),
                    in: 0...max(viewModel.duration, 1),
                    onEditingChanged: { editing in
                        isScrubbing = editing
                        if editing {
                            scrubPosition = viewModel.currentTime
                            cancelAutoHide()
                        } else {
                            viewModel.seek(to: scrubPosition)
                            scheduleAutoHide()
                        }
                    }
                )
                .tint(.blue)

                HStack {
                    Text(formatTimestamp(isScrubbing ? scrubPosition : viewModel.currentTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)
                    Spacer()
                    Text(formatTimestamp(viewModel.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.75)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .background(
            LinearGradient(
                colors: [.black.opacity(0.65), .clear, .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        )
    }

    private var dvdRemoteOverlay: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                VStack(spacing: 10) {
                    HStack {
                        Text("DVD Remote")
                            .font(.caption.bold())
                            .foregroundStyle(Color.orange)
                        Spacer()
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showDvdRemote = false
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color.gray)
                        }
                    }

                    Button {
                        viewModel.performDvdNav(.up)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.headline.bold())
                            .foregroundStyle(Color.white)
                            .frame(width: 44, height: 44)
                            .background(Color.white.opacity(0.16))
                            .clipShape(Circle())
                    }

                    HStack(spacing: 10) {
                        Button {
                            viewModel.performDvdNav(.left)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.headline.bold())
                                .foregroundStyle(Color.white)
                                .frame(width: 44, height: 44)
                                .background(Color.white.opacity(0.16))
                                .clipShape(Circle())
                        }

                        Button {
                            viewModel.performDvdNav(.activate)
                        } label: {
                            Text("OK")
                                .font(.subheadline.bold())
                                .foregroundStyle(Color.white)
                                .frame(width: 52, height: 52)
                                .background(Color.orange)
                                .clipShape(Circle())
                        }

                        Button {
                            viewModel.performDvdNav(.right)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.headline.bold())
                                .foregroundStyle(Color.white)
                                .frame(width: 44, height: 44)
                                .background(Color.white.opacity(0.16))
                                .clipShape(Circle())
                        }
                    }

                    Button {
                        viewModel.performDvdNav(.down)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.headline.bold())
                            .foregroundStyle(Color.white)
                            .frame(width: 44, height: 44)
                            .background(Color.white.opacity(0.16))
                            .clipShape(Circle())
                    }

                    Button {
                        viewModel.openDvdRootMenu()
                    } label: {
                        Label("Menu", systemImage: "house.fill")
                            .font(.caption.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.18))
                            .clipShape(Capsule())
                    }
                }
                .padding(14)
                .frame(width: 196)
                .background(Color(red: 0.08, green: 0.08, blue: 0.12).opacity(0.88))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 1)
                )
                .padding(.trailing, 18)
            }
            Spacer()
        }
    }

    private var discTitlesDrawerOverlay: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showDiscTitlesDrawer = false
                    }
                }

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Disc Titles")
                        .font(.headline)
                        .foregroundStyle(Color.white)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showDiscTitlesDrawer = false
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.gray)
                    }
                }
                .padding(16)

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if viewModel.isScanningIso {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .tint(Color.white)
                                Text("Scanning VIDEO_TS…")
                                    .font(.caption)
                                    .foregroundStyle(Color.gray)
                            }
                            .padding(12)
                        }

                        if !viewModel.vlcTitles.isEmpty {
                            Text("DVD Menu Titles")
                                .font(.caption.bold())
                                .foregroundStyle(Color.orange)
                                .padding(.horizontal, 4)
                                .padding(.top, 4)

                            Button {
                                viewModel.openDvdRootMenu()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showDiscTitlesDrawer = false
                                }
                            } label: {
                                HStack {
                                    Image(systemName: "house.fill")
                                        .foregroundStyle(Color.orange)
                                    Text("Root DVD Menu")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.white)
                                    Spacer()
                                }
                                .padding(10)
                                .background(Color.white.opacity(0.06))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }

                            ForEach(viewModel.vlcTitles) { titleItem in
                                let isCurrent = titleItem.id == viewModel.currentVlcTitleIndex
                                Button {
                                    viewModel.selectVlcTitle(titleItem.id)
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showDiscTitlesDrawer = false
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isCurrent ? "speaker.wave.2.fill" : "play.circle")
                                            .foregroundStyle(isCurrent ? Color.orange : Color.gray)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(titleItem.name)
                                                .font(.subheadline.weight(isCurrent ? .bold : .medium))
                                                .foregroundStyle(Color.white)
                                                .lineLimit(1)
                                            let meta = titleItem.durationMs > 0
                                                ? formatTimestamp(Double(titleItem.durationMs) / 1000.0)
                                                : (titleItem.isMenu ? "Menu" : "")
                                            if !meta.isEmpty {
                                                Text(titleItem.isMenu && titleItem.durationMs > 0 ? "Menu • \(meta)" : meta)
                                                    .font(.caption2)
                                                    .foregroundStyle(Color.gray)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(10)
                                    .background(isCurrent ? Color.orange.opacity(0.24) : Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                            }

                            if viewModel.vlcChapters.count > 1 {
                                Text("Chapters")
                                    .font(.caption.bold())
                                    .foregroundStyle(Color.blue)
                                    .padding(.horizontal, 4)
                                    .padding(.top, 8)

                                ForEach(viewModel.vlcChapters) { chap in
                                    let isChap = chap.id == viewModel.currentVlcChapterIndex
                                    Button {
                                        viewModel.selectVlcChapter(chap.id)
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            showDiscTitlesDrawer = false
                                        }
                                    } label: {
                                        HStack {
                                            Text(chap.name)
                                                .font(.caption.weight(isChap ? .bold : .medium))
                                                .foregroundStyle(Color.white)
                                            Spacer()
                                            Text(formatTimestamp(Double(chap.timeOffsetMs) / 1000.0))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(Color.gray)
                                        }
                                        .padding(10)
                                        .background(isChap ? Color.blue.opacity(0.22) : Color.white.opacity(0.05))
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                }
                            }
                        }

                        if !viewModel.isoTitles.isEmpty {
                            Text("VIDEO_TS Titles (Direct VOB)")
                                .font(.caption.bold())
                                .foregroundStyle(Color.orange)
                                .padding(.horizontal, 4)
                                .padding(.top, viewModel.vlcTitles.isEmpty ? 4 : 10)

                            ForEach(viewModel.isoTitles) { isoTitle in
                                let isCurrent = viewModel.selectedIsoTitleVts == isoTitle.vtsNumber
                                Button {
                                    viewModel.playVirtualVobTitle(isoTitle)
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showDiscTitlesDrawer = false
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isCurrent ? "opticaldisc.fill" : "play.circle")
                                            .foregroundStyle(isCurrent ? Color.orange : Color.gray)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(isoTitle.displayName)
                                                .font(.subheadline.weight(isCurrent ? .bold : .medium))
                                                .foregroundStyle(Color.white)
                                            Text("\(isoTitle.formattedSize) • \(isoTitle.segments.count) VOB part\(isoTitle.segments.count == 1 ? "" : "s")")
                                                .font(.caption2)
                                                .foregroundStyle(Color.gray)
                                        }
                                        Spacer()
                                        if isCurrent {
                                            Text("PLAYING")
                                                .font(.caption2.bold())
                                                .foregroundStyle(Color.orange)
                                        }
                                    }
                                    .padding(10)
                                    .background(isCurrent ? Color.orange.opacity(0.22) : Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                            }
                        } else if !viewModel.isScanningIso && viewModel.vlcTitles.isEmpty {
                            Text("No playable VIDEO_TS titles found inside this ISO.")
                                .font(.caption)
                                .foregroundStyle(Color.gray)
                                .padding(12)
                        }
                    }
                    .padding(12)
                }
            }
            .frame(width: 320)
            .background(Color(red: 0.08, green: 0.08, blue: 0.12).opacity(0.96))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.vertical, 12)
            .padding(.trailing, 12)
        }
    }

    private var episodeDrawerOverlay: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showEpisodeDrawer = false
                    }
                }

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(viewModel.currentEpisode.isPgcVirtualStream ? "Disc / Episodes" : "Episodes")
                        .font(.headline)
                        .foregroundStyle(Color.white)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showEpisodeDrawer = false
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.gray)
                    }
                }
                .padding(16)

                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            if viewModel.currentEpisode.dvdChapters.count > 1 {
                                Text("Chapters")
                                    .font(.caption.bold())
                                    .foregroundStyle(Color.orange)
                                    .padding(.horizontal, 4)

                                ForEach(viewModel.currentEpisode.dvdChapters) { chap in
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            showEpisodeDrawer = false
                                        }
                                        viewModel.seek(to: chap.startSeconds)
                                    } label: {
                                        HStack {
                                            Text(chap.displayName)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Color.white)
                                            Spacer()
                                            Text(formatTimestamp(chap.startSeconds))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(Color.gray)
                                        }
                                        .padding(10)
                                        .background(Color.white.opacity(0.06))
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                }

                                Text("On This Disc")
                                    .font(.caption.bold())
                                    .foregroundStyle(Color.blue)
                                    .padding(.horizontal, 4)
                                    .padding(.top, 8)
                            }

                            ForEach(viewModel.episodes) { ep in
                                let isCurrent = ep.id == viewModel.currentEpisode.id
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showEpisodeDrawer = false
                                    }
                                    viewModel.switchToEpisode(ep)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isCurrent ? "speaker.wave.2.fill" : "play.circle")
                                            .foregroundStyle(isCurrent ? .blue : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(ep.shortTitle)
                                                .font(.subheadline.weight(isCurrent ? .bold : .medium))
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            if let sub = ep.subtitle, !sub.isEmpty {
                                                Text(sub)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(10)
                                    .background(isCurrent ? Color.blue.opacity(0.22) : Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .id(ep.id)
                            }
                        }
                        .padding(12)
                    }
                    .onAppear {
                        proxy.scrollTo(viewModel.currentEpisode.id, anchor: .center)
                    }
                }
            }
            .frame(width: 300)
            .background(Color(red: 0.08, green: 0.08, blue: 0.12).opacity(0.96))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.vertical, 12)
            .padding(.trailing, 12)
        }
    }

    private func handleCCTap() {
        let tracks = viewModel.selectableSubtitles
        if viewModel.hasActiveSubtitles {
            viewModel.disableSubtitles()
            scheduleAutoHide()
        } else if tracks.count == 1 {
            viewModel.selectSubtitleTrack(tracks[0].id)
            scheduleAutoHide()
        } else if tracks.count > 1 {
            showSubtitleDialog = true
        }
    }

    private func toggleControlsVisibility() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showControls.toggle()
        }
        if showControls {
            scheduleAutoHide()
        } else {
            cancelAutoHide()
        }
    }

    private func performDoubleTapSkip(_ delta: Double) {
        viewModel.skip(seconds: delta)
        let label = delta < 0 ? "-10s" : "+10s"
        withAnimation(.easeOut(duration: 0.15)) {
            doubleTapFeedback = label
        }
        if showControls {
            scheduleAutoHide()
        }
        Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            await MainActor.run {
                if doubleTapFeedback == label {
                    withAnimation(.easeIn(duration: 0.2)) {
                        doubleTapFeedback = nil
                    }
                }
            }
        }
    }

    private func closePlayer() {
        cancelAutoHide()
        viewModel.stopAndSave()
        resetOrientation()
        onClose()
    }

    private func cancelAutoHide() {
        hideTask?.cancel()
        hideTask = nil
    }

    private func scheduleAutoHide() {
        cancelAutoHide()
        guard !isScrubbing && !showEpisodeDrawer && !showDiscTitlesDrawer && !showDvdRemote && !showSubtitleDialog else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if viewModel.isPlaying && !isScrubbing && !showEpisodeDrawer && !showDiscTitlesDrawer && !showDvdRemote && !showSubtitleDialog {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        showControls = false
                    }
                }
            }
        }
    }

    private func toggleLandscape() {
        isLandscape.toggle()
        let mask: UIInterfaceOrientationMask = isLandscape ? .landscape : .portrait
        AppDelegate.orientationLock = mask
        requestGeometry(mask)
        scheduleAutoHide()
    }

    private func resetOrientation() {
        AppDelegate.orientationLock = .allButUpsideDown
        requestGeometry(.portrait)
    }

    private func requestGeometry(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    private func formatTimestamp(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

// MARK: - AVPlayer Fallback (MP4 / M4V / MOV)

private struct AVPlayerViewControllerWrapper: UIViewControllerRepresentable {
    let fileId: String
    let asset: AVURLAsset
    var persistProgress: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator(fileId: fileId, persistProgress: persistProgress)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Proceed if audio session setup fails on simulator
        }

        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.allowsExternalPlayback = true

        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = false
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.showsPlaybackControls = true

        context.coordinator.configure(player: player, item: playerItem)
        player.play()
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        MainActor.assumeIsolated {
            coordinator.teardown()
        }
        uiViewController.player?.pause()
        uiViewController.player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @MainActor
    final class Coordinator {
        private let fileId: String
        private let persistProgress: Bool
        private weak var player: AVPlayer?
        private var timeObserverToken: Any?
        private var statusObservation: NSKeyValueObservation?
        private var timeControlStatusObservation: NSKeyValueObservation?
        private var didSeekToSavedPosition = false
        private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []

        nonisolated init(fileId: String, persistProgress: Bool) {
            self.fileId = fileId
            self.persistProgress = persistProgress
        }

        deinit {
            for token in lifecycleObservers {
                NotificationCenter.default.removeObserver(token)
            }
        }

        func configure(player: AVPlayer, item: AVPlayerItem) {
            self.player = player
            let nc = NotificationCenter.default
            lifecycleObservers.append(
                nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.persistCurrentTime()
                        self?.player?.pause()
                        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                    }
                }
            )
            lifecycleObservers.append(
                nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.persistCurrentTime()
                        self?.player?.pause()
                    }
                }
            )

            guard persistProgress else { return }

            if let saved = PlaybackStore.shared.progress(for: fileId),
               saved.position > 1,
               (saved.duration <= 0 || saved.fraction < 0.95) {
                let targetTime = CMTime(seconds: saved.position, preferredTimescale: 600)
                statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self, weak player] observedItem, _ in
                    guard let self, let player else { return }
                    Task { @MainActor in
                        guard !self.didSeekToSavedPosition, observedItem.status == .readyToPlay else { return }
                        self.didSeekToSavedPosition = true
                        _ = await player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                }
            }

            let interval = CMTime(seconds: 5, preferredTimescale: 1)
            timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.persistCurrentTime()
                }
            }

            timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
                let isPaused = observedPlayer.timeControlStatus == .paused
                Task { @MainActor in
                    guard let self, isPaused else { return }
                    self.persistCurrentTime()
                    SyncManager.shared.scheduleSyncAfterChange()
                }
            }
        }

        func persistCurrentTime() {
            guard persistProgress, let player, let item = player.currentItem else { return }
            let current = player.currentTime().seconds
            let duration = item.duration.seconds
            PlaybackStore.shared.save(
                fileId: fileId,
                position: current.isFinite ? current : 0,
                duration: duration.isFinite ? duration : 0
            )
        }

        func teardown() {
            let nc = NotificationCenter.default
            for token in lifecycleObservers {
                nc.removeObserver(token)
            }
            lifecycleObservers.removeAll()
            if persistProgress {
                persistCurrentTime()
                SyncManager.shared.scheduleSyncAfterChange()
            }
            statusObservation?.invalidate()
            statusObservation = nil
            timeControlStatusObservation?.invalidate()
            timeControlStatusObservation = nil
            if let token = timeObserverToken, let player {
                player.removeTimeObserver(token)
            }
            timeObserverToken = nil
        }
    }
}
