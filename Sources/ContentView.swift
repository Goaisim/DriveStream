import AVFoundation
import SwiftUI
import UIKit

// MARK: - View Models & Domain Models

struct MediaItem: Identifiable, Hashable {
    let file: DriveFile
    let parsed: ParsedMediaInfo
    var metadata: TMDBMetadata?

    var id: String { file.id }

    var showTitle: String {
        metadata?.title ?? parsed.title
    }

    var episodeCode: String? {
        parsed.episodeCode
    }

    var discLabel: String? {
        parsed.discLabel
    }

    var isIso: Bool {
        file.isIso
    }

    var episodeTitle: String? {
        metadata?.episodeTitle
    }

    var overview: String? {
        metadata?.overview
    }

    var stillURL: URL? {
        metadata?.stillURL ?? file.thumbnailLink.flatMap(URL.init(string:))
    }

    var posterURL: URL? {
        metadata?.posterURL ?? stillURL
    }
}

struct ShowGroup: Identifiable, Hashable {
    let id: String
    let rawTitle: String
    let title: String
    let items: [MediaItem]

    var posterURL: URL? {
        items.compactMap(\.posterURL).first
    }

    var seasons: [Int] {
        let numbers = Set(items.compactMap { $0.parsed.season })
        return numbers.sorted()
    }

    var isSeries: Bool {
        items.count > 1 || items.contains(where: { $0.parsed.isEpisode })
    }

    var hasIso: Bool {
        items.contains(where: \.isIso)
    }

    var allIso: Bool {
        !items.isEmpty && items.allSatisfy(\.isIso)
    }
}

struct ActivePlayback: Identifiable {
    let id: String
    let episodes: [PlayerEpisode]
    let initialEpisode: PlayerEpisode
    let engine: PlaybackEngine
}

@MainActor
final class LibraryViewModel: ObservableObject {
    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?

    private let driveService = DriveService()
    private var loadGeneration = 0

    var showGroups: [ShowGroup] {
        let validItems = items.filter { !$0.file.isFolder }
        let nonSeasonShowKeys = Set(
            validItems
                .filter { !TMDBService.shared.isSeasonOnlyTitle($0.showTitle) }
                .map { TMDBService.shared.normalizedShowKey($0.parsed.title) }
        )
        let soleShowKey = nonSeasonShowKeys.count == 1 ? nonSeasonShowKeys.first : nil

        let grouped = Dictionary(grouping: validItems) { item -> String in
            let key = TMDBService.shared.normalizedShowKey(item.parsed.title)
            if TMDBService.shared.isSeasonOnlyTitle(item.parsed.title), let soleShowKey {
                return soleShowKey
            }
            return key
        }

        return grouped.compactMap { key, groupItems -> ShowGroup? in
            let sorted = groupItems.sorted { lhs, rhs in
                let ls = lhs.parsed.season ?? Int.max
                let rs = rhs.parsed.season ?? Int.max
                if ls != rs { return ls < rs }
                let le = lhs.parsed.episode ?? Int.max
                let re = rhs.parsed.episode ?? Int.max
                if le != re { return le < re }
                return lhs.file.name.localizedStandardCompare(rhs.file.name) == .orderedAscending
            }
            let rawTitle = sorted.first(where: { !TMDBService.shared.isSeasonOnlyTitle($0.parsed.title) })?.parsed.title
                ?? sorted.first?.parsed.title
                ?? "Videos"
            let displayTitle = sorted.first(where: { !TMDBService.shared.isSeasonOnlyTitle($0.showTitle) })?.showTitle ?? rawTitle
            if TMDBService.shared.isSeasonOnlyTitle(displayTitle) {
                return nil
            }
            return ShowGroup(
                id: key.isEmpty ? UUID().uuidString : key,
                rawTitle: rawTitle,
                title: displayTitle,
                items: sorted
            )
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func group(forID id: String) -> ShowGroup? {
        showGroups.first { $0.id == id }
    }

    func loadLibrary(authManager: AuthManager, folderID: String) async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        errorMessage = nil

        do {
            let files = try await driveService.fetchVideoFiles(folderID: folderID, authManager: authManager)
            guard generation == loadGeneration else { return }

            let initialItems = files.map { file in
                MediaItem(
                    file: file,
                    parsed: TMDBService.shared.parseFilename(
                        file.name,
                        folderHint: file.folderName,
                        parentFolderNames: file.parentFolderNames ?? []
                    ),
                    metadata: nil
                )
            }
            items = initialItems
            isLoading = false

            guard !initialItems.isEmpty else { return }
            await enrichMetadata(for: initialItems, generation: generation)
        } catch {
            guard generation == loadGeneration else { return }
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    func refreshEnrichedMetadata() async {
        guard !items.isEmpty else { return }
        loadGeneration += 1
        let generation = loadGeneration
        await enrichMetadata(for: items, generation: generation)
    }

    func makePlayback(for item: MediaItem, in orderedItems: [MediaItem]? = nil, authManager: AuthManager) async -> ActivePlayback? {
        let queueSource = orderedItems ?? showGroups.first(where: { group in
            group.items.contains(where: { $0.id == item.id })
        })?.items ?? [item]

        let episodes = queueSource.map(playerEpisode(from:))
        let targetId = item.file.effectiveId
        let initial = episodes.first(where: { $0.id == targetId }) ?? playerEpisode(from: item)

        if item.file.prefersVLCPlayer {
            return ActivePlayback(
                id: targetId,
                episodes: episodes,
                initialEpisode: initial,
                engine: .vlc
            )
        }

        do {
            let token = try await authManager.validAccessToken()
            let asset = driveService.makePlayerAsset(for: targetId, accessToken: token)
            return ActivePlayback(
                id: targetId,
                episodes: episodes,
                initialEpisode: initial,
                engine: .avPlayer(asset)
            )
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func playerEpisode(from item: MediaItem) -> PlayerEpisode {
        let displayTitle: String
        if let code = item.episodeCode, let epTitle = item.episodeTitle, epTitle != code {
            displayTitle = "\(item.showTitle) • \(code) \(epTitle)"
        } else if let code = item.episodeCode {
            displayTitle = "\(item.showTitle) • \(code)"
        } else if let disc = item.discLabel {
            displayTitle = "\(item.showTitle) • \(disc)"
        } else {
            displayTitle = item.showTitle
        }

        let shortTitle: String
        if let code = item.episodeCode, let epTitle = item.episodeTitle, epTitle != code {
            shortTitle = "\(code) • \(epTitle)"
        } else if let code = item.episodeCode {
            shortTitle = code
        } else if let disc = item.discLabel {
            shortTitle = item.isIso ? "\(disc) (DVD ISO)" : disc
        } else {
            shortTitle = item.file.name
        }

        return PlayerEpisode(
            id: item.file.effectiveId,
            title: displayTitle,
            shortTitle: shortTitle,
            subtitle: item.file.formattedSize,
            episodeCode: item.episodeCode ?? item.discLabel,
            stillURL: item.stillURL,
            prefersVLC: item.file.prefersVLCPlayer,
            isIso: item.isIso
        )
    }

    private func enrichMetadata(for sourceItems: [MediaItem], generation: Int) async {
        var updated = sourceItems
        let batchSize = 6

        for start in stride(from: 0, to: sourceItems.count, by: batchSize) {
            guard generation == loadGeneration else { return }
            let end = min(start + batchSize, sourceItems.count)

            await withTaskGroup(of: (Int, TMDBMetadata).self) { group in
                for idx in start..<end {
                    let file = sourceItems[idx].file
                    group.addTask {
                        let meta = await TMDBService.shared.metadata(for: file)
                        return (idx, meta)
                    }
                }
                for await (idx, meta) in group {
                    updated[idx].metadata = meta
                }
            }

            guard generation == loadGeneration else { return }
            items = updated
        }
    }
}

// MARK: - Root Content View

struct ContentView: View {
    @EnvironmentObject private var authManager: AuthManager
    @ObservedObject private var linksManager = SavedLinksManager.shared
    @State private var bypassSignIn = false

    var body: some View {
        Group {
            if authManager.isAuthenticated || bypassSignIn || !linksManager.links.isEmpty {
                LibraryHomeView()
            } else {
                SignInView(onContinueLinksOnly: { bypassSignIn = true })
            }
        }
        .onChange(of: authManager.isAuthenticated) { _, authenticated in
            if authenticated {
                bypassSignIn = false
            }
        }
        .animation(.easeInOut(duration: 0.25), value: authManager.isAuthenticated)
    }
}

// MARK: - Sign In View

private struct SignInView: View {
    @EnvironmentObject private var authManager: AuthManager
    let onContinueLinksOnly: () -> Void

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.09, blue: 0.14), .black],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 28) {
                Spacer()

                ZStack {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color.blue.opacity(0.18))
                        .frame(width: 92, height: 92)
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.blue)
                }

                VStack(spacing: 10) {
                    Text("DriveStream")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)

                    Text("Stream MKV, AVI, and MP4 videos directly from Google Drive with MobileVLCKit, instant scrubbing, and automatic show artwork.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                if let error = authManager.authError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Spacer()

                VStack(spacing: 12) {
                    Button {
                        Task { await authManager.signIn() }
                    } label: {
                        HStack(spacing: 10) {
                            if authManager.isSigningIn {
                                ProgressView()
                                    .tint(.black)
                            } else {
                                Image(systemName: "person.crop.circle.badge.checkmark")
                                    .font(.headline)
                            }
                            Text(authManager.isSigningIn ? "Signing In…" : "Sign in with Google")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Color.white)
                        .foregroundStyle(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .disabled(authManager.isSigningIn)

                    Button(action: onContinueLinksOnly) {
                        Text("Use Web Links Only")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.white.opacity(0.1))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 36)
            }
        }
    }
}

// MARK: - Library Home View

private struct CoverFinderTarget: Identifiable {
    let id: String
    let rawTitle: String
    let displayTitle: String
}

private enum LinkEditorMode: Identifiable {
    case add
    case edit(SavedLink)

    var id: String {
        switch self {
        case .add:
            return "add"
        case .edit(let link):
            return "edit_\(link.id.uuidString)"
        }
    }

    var existingLink: SavedLink? {
        switch self {
        case .add:
            return nil
        case .edit(let link):
            return link
        }
    }
}

private struct LibraryHomeView: View {
    @EnvironmentObject private var authManager: AuthManager
    @StateObject private var viewModel = LibraryViewModel()
    @ObservedObject private var playbackStore = PlaybackStore.shared
    @ObservedObject private var linksManager = SavedLinksManager.shared
    @ObservedObject private var syncManager = SyncManager.shared

    @AppStorage("drive_folder_id") private var folderID = DriveService.defaultFolderID

    @State private var showSettings = false
    @State private var showSoulseekHub = false
    @State private var activePlayback: ActivePlayback?
    @State private var activeDvdDisc: MediaItem?
    @State private var coverFinderTarget: CoverFinderTarget?
    @State private var linkEditorMode: LinkEditorMode?
    @State private var pendingWebLinkToOpen: SavedLink?
    @State private var activeWebLink: SavedLink?
    @State private var hasLoadedOnce = false

    private var continueWatchingItems: [(item: MediaItem, progress: PlaybackProgress)] {
        viewModel.items.compactMap { item in
            guard let progress = playbackStore.progress(for: item.file.effectiveId), progress.isInProgress else {
                return nil
            }
            return (item, progress)
        }
        .sorted { $0.progress.updatedAt > $1.progress.updatedAt }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.04, green: 0.04, blue: 0.06)
                    .ignoresSafeArea()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if let error = viewModel.errorMessage {
                            errorBanner(error)
                        }

                        if !linksManager.links.isEmpty {
                            webLinksSection
                        }

                        if !continueWatchingItems.isEmpty {
                            continueWatchingSection
                        }

                        librarySection
                    }
                    .padding(.vertical, 12)
                }
                .refreshable {
                    await reload()
                }
                .sheet(item: $linkEditorMode, onDismiss: {
                    if let pending = pendingWebLinkToOpen {
                        pendingWebLinkToOpen = nil
                        activeWebLink = pending
                    }
                }) { mode in
                    LinkEditorSheet(
                        existingLink: mode.existingLink,
                        onSave: { title, urlString in
                            saveLink(mode: mode, title: title, urlString: urlString)
                        },
                        onSaveAndOpen: { title, urlString in
                            if let saved = saveLink(mode: mode, title: title, urlString: urlString) {
                                pendingWebLinkToOpen = saved
                            }
                        }
                    )
                }
            }
            .fullScreenCover(item: $activeWebLink) { link in
                if let url = link.url {
                    AdBlockBrowserView(initialURL: url)
                }
            }
            .navigationTitle("DriveStream")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        linkEditorMode = .add
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus.circle.fill")
                            Text("Add Link")
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showSoulseekHub = true
                    } label: {
                        Label("Soulseek", systemImage: "arrow.down.circle.fill")
                    }

                    Button {
                        Task { await reload() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(viewModel.isLoading)

                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .task {
                LocalStreamProxy.shared.start()
                AdBlockEngine.shared.prepare()
                guard !hasLoadedOnce else { return }
                hasLoadedOnce = true
                if authManager.isAuthenticated {
                    Task { await SyncManager.shared.syncOnLaunch() }
                    await reload()
                }
            }
            .onChange(of: authManager.isAuthenticated) { _, authenticated in
                if authenticated {
                    Task {
                        await SyncManager.shared.syncOnLaunch()
                        await reload()
                    }
                }
            }
            .onChange(of: syncManager.coversRevision) { _, _ in
                Task {
                    await viewModel.refreshEnrichedMetadata()
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(
                    folderID: $folderID,
                    onSaveOrChange: {
                        Task { await reload() }
                    }
                )
            }
            .sheet(isPresented: $showSoulseekHub) {
                SoulseekView(
                    targetFolderId: folderID,
                    onLibraryItemAdded: {
                        if authManager.isAuthenticated {
                            await reload()
                        }
                    }
                )
            }
            .sheet(item: $coverFinderTarget) { target in
                CoverFinderSheet(
                    rawShowTitle: target.rawTitle,
                    initialQuery: target.displayTitle
                ) {
                    await viewModel.refreshEnrichedMetadata()
                }
            }
            .fullScreenCover(item: $activePlayback) { playback in
                VideoPlayerView(
                    episodes: playback.episodes,
                    initialEpisode: playback.initialEpisode,
                    engine: playback.engine
                )
            }
            .fullScreenCover(item: $activeDvdDisc) { discItem in
                DvdDiscHomeView(item: discItem) {
                    activeDvdDisc = nil
                }
            }
        }
    }

    private var webLinksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Web Links")
                .font(.title3.bold())
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(linksManager.links) { link in
                        Button {
                            openWebLink(link)
                        } label: {
                            SavedLinkCard(link: link)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                openWebLink(link)
                            } label: {
                                Label("Open", systemImage: "play.circle")
                            }

                            Button {
                                linkEditorMode = .edit(link)
                            } label: {
                                Label("Edit", systemImage: "pencil")
                            }

                            Button(role: .destructive) {
                                linksManager.deleteLink(id: link.id)
                                SyncManager.shared.scheduleSyncAfterChange()
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Continue Watching")
                .font(.title3.bold())
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(continueWatchingItems, id: \.item.id) { entry in
                        Button {
                            play(entry.item, in: nil)
                        } label: {
                            ContinueWatchingCard(item: entry.item, progress: entry.progress)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                playbackStore.clearProgress(for: entry.item.file.effectiveId)
                            } label: {
                                Label("Remove from Continue Watching", systemImage: "xmark.circle")
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Google Drive Library")
                    .font(.title3.bold())
                Spacer()
                if viewModel.isLoading && !viewModel.showGroups.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)

            if !authManager.isAuthenticated {
                driveSignInCard
            } else if viewModel.isLoading && viewModel.items.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Scanning Google Drive…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(16)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 16)
            } else if viewModel.showGroups.isEmpty && viewModel.errorMessage == nil {
                VStack(alignment: .leading, spacing: 10) {
                    Label("No Videos Found", systemImage: "film.stack")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(folderID.isEmpty ? "No video files were found in your Google Drive." : "No videos found in the configured Folder ID. Check Settings or tap Refresh.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await reload() }
                    } label: {
                        Label("Refresh Google Drive", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 16)
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150), spacing: 16)],
                    spacing: 20
                ) {
                    ForEach(viewModel.showGroups) { group in
                        if group.isSeries {
                            NavigationLink {
                                ShowDetailView(
                                    groupID: group.id,
                                    fallbackGroup: group,
                                    viewModel: viewModel,
                                    onPlay: { item in
                                        play(item, in: group.items)
                                    }
                                )
                            } label: {
                                ShowCard(group: group)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    coverFinderTarget = CoverFinderTarget(
                                        id: group.id,
                                        rawTitle: group.rawTitle,
                                        displayTitle: group.title
                                    )
                                } label: {
                                    Label("Find Cover / Match Show", systemImage: "wand.and.stars")
                                }
                            }
                        } else if let singleItem = group.items.first {
                            Button {
                                play(singleItem, in: group.items)
                            } label: {
                                ShowCard(group: group)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    coverFinderTarget = CoverFinderTarget(
                                        id: group.id,
                                        rawTitle: group.rawTitle,
                                        displayTitle: group.title
                                    )
                                } label: {
                                    Label("Find Cover / Match Show", systemImage: "wand.and.stars")
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var driveSignInCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Connect Google Drive", systemImage: "externaldrive.badge.icloud")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            Text("Sign in with Google to stream your Shows & Movies below your Web Links.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = authManager.authError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
            Button {
                Task { await authManager.signIn() }
            } label: {
                HStack(spacing: 8) {
                    if authManager.isSigningIn {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.black)
                    } else {
                        Image(systemName: "person.crop.circle.badge.checkmark")
                    }
                    Text(authManager.isSigningIn ? "Signing In…" : "Sign in with Google")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.white)
                .foregroundStyle(.black)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .disabled(authManager.isSigningIn)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white)
            Spacer()
        }
        .padding(12)
        .background(Color.red.opacity(0.22))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func reload() async {
        guard authManager.isAuthenticated else { return }
        await viewModel.loadLibrary(
            authManager: authManager,
            folderID: folderID
        )
    }

    private func play(_ item: MediaItem, in orderedItems: [MediaItem]? = nil) {
        if item.isIso {
            activeDvdDisc = item
            return
        }
        Task {
            activePlayback = await viewModel.makePlayback(
                for: item,
                in: orderedItems,
                authManager: authManager
            )
        }
    }

    private func openWebLink(_ link: SavedLink) {
        guard link.url != nil else { return }
        activeWebLink = link
    }

    @discardableResult
    private func saveLink(mode: LinkEditorMode, title: String, urlString: String) -> SavedLink? {
        let saved: SavedLink?
        switch mode {
        case .add:
            saved = linksManager.addLink(title: title, urlString: urlString)
        case .edit(let existing):
            saved = linksManager.updateLink(id: existing.id, title: title, urlString: urlString)
        }
        if saved != nil {
            SyncManager.shared.scheduleSyncAfterChange()
        }
        return saved
    }
}

// MARK: - Cards

private struct ContinueWatchingCard: View {
    let item: MediaItem
    let progress: PlaybackProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                Color.white.opacity(0.08)
                    .frame(width: 230, height: 129)
                    .overlay {
                        RemoteThumbnailView(url: item.stillURL, fallbackSymbol: "play.fill")
                    }
                    .frame(width: 230, height: 129)
                    .clipped()
                    .cornerRadius(12)

                LinearGradient(
                    colors: [.clear, .black.opacity(0.75)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .frame(width: 230, height: 129)
                .cornerRadius(12)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        if item.isIso {
                            Text("DVD ISO")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.92))
                                .clipShape(Capsule())
                        }
                        if let badge = item.episodeCode ?? item.discLabel {
                            Text(badge)
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.ultraThinMaterial)
                                .clipShape(Capsule())
                        }
                    }

                    ProgressView(value: progress.fraction)
                        .tint(.blue)
                }
                .padding(8)
            }
            .frame(width: 230, height: 129)

            Text(item.showTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .frame(width: 230, alignment: .leading)

            Text(subtitleText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 230, alignment: .leading)
        }
    }

    private var subtitleText: String {
        if let epTitle = item.episodeTitle, !epTitle.isEmpty, epTitle != item.episodeCode {
            return epTitle
        }
        return formatRemaining(progress)
    }

    private func formatRemaining(_ progress: PlaybackProgress) -> String {
        guard progress.duration > 0 else {
            return "Resume at \(formatTime(progress.position))"
        }
        let remaining = max(progress.duration - progress.position, 0)
        let mins = Int(remaining / 60)
        return mins > 0 ? "\(mins)m left" : "<1m left"
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

private struct ShowCard: View {
    let group: ShowGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Color.white.opacity(0.06)
                    .frame(height: 225)
                    .overlay {
                        RemoteThumbnailView(url: group.posterURL, fallbackSymbol: group.hasIso ? "opticaldisc" : (group.isSeries ? "tv" : "film"))
                            .aspectRatio(2 / 3, contentMode: .fill)
                    }
                    .frame(height: 225)
                    .clipped()
                    .cornerRadius(12)

                if group.hasIso {
                    VStack {
                        HStack {
                            Text("DVD ISO")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.orange.opacity(0.92))
                                .clipShape(Capsule())
                                .padding(8)
                            Spacer()
                        }
                        Spacer()
                    }
                }

                if group.isSeries {
                    VStack {
                        HStack {
                            Spacer()
                            let unit = group.allIso ? (group.items.count == 1 ? "disc" : "discs") : "ep"
                            Text("\(group.items.count) \(unit)")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.78))
                                .clipShape(Capsule())
                                .padding(8)
                        }
                        Spacer()
                    }
                }
            }
            .frame(height: 225)
            .clipped()
            .cornerRadius(12)

            Text(group.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            if group.items.count == 1, let single = group.items.first, single.isIso {
                Text(single.discLabel.map { "\($0) • DVD ISO" } ?? "DVD ISO")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Show Detail View

private struct ShowDetailView: View {
    let groupID: String
    let fallbackGroup: ShowGroup
    @ObservedObject var viewModel: LibraryViewModel
    let onPlay: (MediaItem) -> Void

    @ObservedObject private var playbackStore = PlaybackStore.shared
    @State private var selectedSeason: Int?
    @State private var showCoverFinder = false

    private var group: ShowGroup {
        viewModel.group(forID: groupID) ?? fallbackGroup
    }

    init(
        groupID: String,
        fallbackGroup: ShowGroup,
        viewModel: LibraryViewModel,
        onPlay: @escaping (MediaItem) -> Void
    ) {
        self.groupID = groupID
        self.fallbackGroup = fallbackGroup
        self.viewModel = viewModel
        self.onPlay = onPlay
        _selectedSeason = State(initialValue: fallbackGroup.seasons.first)
    }

    private var showSeasonPicker: Bool {
        group.seasons.count > 1 && group.items.allSatisfy { $0.parsed.season != nil }
    }

    private var filteredItems: [MediaItem] {
        guard showSeasonPicker, let selectedSeason else {
            return group.items
        }
        return group.items.filter { $0.parsed.season == selectedSeason }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if showSeasonPicker {
                    Picker("Season", selection: $selectedSeason) {
                        ForEach(group.seasons, id: \.self) { season in
                            Text("Season \(season)").tag(Optional(season))
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                }

                ForEach(filteredItems) { item in
                    Button {
                        onPlay(item)
                    } label: {
                        EpisodeRow(
                            item: item,
                            progress: playbackStore.progress(for: item.file.effectiveId)
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                }
            }
            .padding(.vertical, 12)
        }
        .background(Color(red: 0.04, green: 0.04, blue: 0.06).ignoresSafeArea())
        .navigationTitle(group.title)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showCoverFinder = true
                } label: {
                    Label("Find Cover", systemImage: "wand.and.stars")
                }
            }
        }
        .sheet(isPresented: $showCoverFinder) {
            CoverFinderSheet(
                rawShowTitle: group.rawTitle,
                initialQuery: group.title
            ) {
                await viewModel.refreshEnrichedMetadata()
            }
        }
    }
}

private struct EpisodeRow: View {
    let item: MediaItem
    let progress: PlaybackProgress?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .bottom) {
                Color.white.opacity(0.08)
                    .frame(width: 142, height: 80)
                    .overlay {
                        RemoteThumbnailView(url: item.stillURL, fallbackSymbol: "play.circle")
                    }
                    .frame(width: 142, height: 80)
                    .clipped()
                    .cornerRadius(10)

                if let progress, progress.isInProgress {
                    ProgressView(value: progress.fraction)
                        .tint(.blue)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)
                }
            }
            .frame(width: 142, height: 80)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if item.isIso {
                        Text("DVD ISO")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.92))
                            .clipShape(Capsule())
                    }
                    if let code = item.episodeCode ?? item.discLabel {
                        Text(item.isIso && item.episodeCode == nil ? "\(code) • DVD ISO" : code)
                            .font(.caption.bold())
                            .foregroundStyle(item.isIso ? Color.orange : Color.blue)
                    }
                    if let size = item.file.formattedSize {
                        Text(size)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                if let overview = item.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var displayName: String {
        if let epTitle = item.episodeTitle, !epTitle.isEmpty, epTitle != item.episodeCode {
            return epTitle
        }
        if let disc = item.discLabel {
            return "\(item.showTitle) • \(disc)"
        }
        return item.file.name
    }
}

// MARK: - Cover Finder Sheet

private struct CoverFinderSheet: View {
    let rawShowTitle: String
    let initialQuery: String
    let onApplied: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [CoverSearchResult] = []
    @State private var isSearching = false
    @State private var isApplying = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        TextField("Search show or movie title…", text: $query)
                            .submitLabel(.search)
                            .onSubmit {
                                Task { await runSearch() }
                            }
                        Button {
                            Task { await runSearch() }
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .disabled(isSearching || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if isSearching {
                    HStack {
                        Spacer()
                        ProgressView("Searching Movies & TV Shows…")
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                } else if results.isEmpty {
                    ContentUnavailableView(
                        "No Matches",
                        systemImage: "magnifyingglass",
                        description: Text("Try a shorter show or movie title.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    Section("Tap a Match to Apply Cover & Metadata") {
                        ForEach(results) { result in
                            Button {
                                Task {
                                    isApplying = true
                                    await TMDBService.shared.applyCoverSelection(result, forShowTitle: rawShowTitle)
                                    SyncManager.shared.scheduleSyncAfterChange()
                                    await onApplied()
                                    isApplying = false
                                    dismiss()
                                }
                            } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    Color.white.opacity(0.08)
                                        .frame(width: 60, height: 90)
                                        .overlay {
                                            RemoteThumbnailView(url: result.posterURL, fallbackSymbol: "tv")
                                        }
                                        .frame(width: 60, height: 90)
                                        .clipped()
                                        .cornerRadius(8)

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(result.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)

                                        HStack(spacing: 6) {
                                            Text(result.kindLabel)
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(result.isMovie ? Color.orange.opacity(0.22) : Color.purple.opacity(0.22))
                                                .foregroundStyle(result.isMovie ? Color.orange : Color.purple)
                                                .clipShape(Capsule())

                                            Text(result.source.label)
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.blue.opacity(0.2))
                                                .foregroundStyle(.blue)
                                                .clipShape(Capsule())
                                        }

                                        if let summary = result.summary, !summary.isEmpty {
                                            Text(summary)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(3)
                                        }
                                    }
                                }
                            }
                            .disabled(isApplying)
                        }
                    }
                }
            }
            .navigationTitle("Find Cover / Match")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                }
            }
            .task {
                query = initialQuery
                await runSearch()
            }
        }
    }

    private func runSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        results = await TMDBService.shared.searchShowCandidates(query: trimmed)
        isSearching = false
    }
}

// MARK: - Settings View

private struct SettingsView: View {
    @EnvironmentObject private var authManager: AuthManager
    @ObservedObject private var syncManager = SyncManager.shared
    @Environment(\.dismiss) private var dismiss

    @Binding var folderID: String
    let onSaveOrChange: () -> Void

    @AppStorage("dvd_open_to_start_menu") private var openDvdToStartMenu = false
    @ObservedObject private var soulseek = SoulseekService.shared
    @State private var draftFolderID = ""
    @State private var draftPeerHost = ""
    @State private var draftSoulseekHost = ""
    @State private var draftTVHost = "192.168.1.181"
    @State private var discoveredTVs: [DiscoveredTV] = []
    @State private var isScanningTVs = false
    @State private var isPushingTVLogin = false
    @State private var tvPushStatus: String?
    @State private var tvPushIsError = false
    @State private var copiedSessionCode = false
    @State private var clearedCache = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Google Drive Folder ID (optional)", text: $draftFolderID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Google Drive")
                } footer: {
                    Text("Paste the ID from the end of a Drive folder URL (drive.google.com/drive/folders/<ID>), or leave blank to scan all videos in your Drive.")
                }

                Section {
                    HStack {
                        Text("Status")
                        Spacer()
                        if syncManager.isSyncing || syncManager.isScanning {
                            ProgressView()
                                .padding(.trailing, 6)
                        }
                        Text(syncManager.statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if authManager.hasAppDataScope {
                        Label("Google Drive Cloud Sync Enabled", systemImage: "checkmark.icloud.fill")
                            .foregroundStyle(.green)
                    } else if authManager.isAuthenticated {
                        Button {
                            Task {
                                await authManager.enableCloudSync()
                                if authManager.hasAppDataScope {
                                    await syncManager.syncAll()
                                }
                            }
                        } label: {
                            Label("Enable Cloud Sync", systemImage: "icloud.and.arrow.up")
                        }
                    }

                    TextField("Fire TV IP (e.g. 192.168.1.42)", text: $draftPeerHost)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        syncManager.peerHost = draftPeerHost
                        Task {
                            if let found = await syncManager.scanLocalNetworkForFireTV() {
                                draftPeerHost = found
                            }
                        }
                    } label: {
                        Label(
                            syncManager.isScanning ? "Scanning Home Wi-Fi…" : "Scan Wi-Fi for Fire TV",
                            systemImage: "wifi.circle"
                        )
                    }
                    .disabled(syncManager.isScanning)

                    Button {
                        syncManager.peerHost = draftPeerHost
                        Task {
                            await syncManager.syncAll(discoverIfMissing: false)
                        }
                    } label: {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(syncManager.isSyncing || syncManager.isScanning)
                } header: {
                    Text("Cross-Device Sync (iOS ↔ Fire TV)")
                } footer: {
                    Text("Syncs Web Links, Watch Progress, and Matched Covers over Home Wi-Fi (:8766) with zero re-login, plus Google Drive appDataFolder when authorized.")
                }

                Section {
                    HStack {
                        Text("Bridge Status")
                        Spacer()
                        if soulseek.isScanning {
                            ProgressView()
                                .padding(.trailing, 6)
                        }
                        Text(soulseek.statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    TextField("PC Bridge IP (e.g. 192.168.0.105)", text: $draftSoulseekHost)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        Task {
                            await soulseek.scanWiFiForBridge()
                            draftSoulseekHost = syncManager.soulseekBridgeHost
                        }
                    } label: {
                        Label(
                            soulseek.isScanning ? "Scanning Wi-Fi for PC Bridge…" : "Scan Wi-Fi for PC Bridge",
                            systemImage: "wifi"
                        )
                    }
                    .disabled(soulseek.isScanning)
                } header: {
                    Text("Soulseek PC Bridge (:5031)")
                } footer: {
                    Text("Connects to drive_uploader_bridge.py on your PC and syncs the bridge IP to your Fire TV / Shield.")
                }

                Section {
                    Toggle("Open DVD ISOs Directly to Start Menu", isOn: $openDvdToStartMenu)
                } header: {
                    Text("DVD Playback")
                } footer: {
                    Text("When off, tapping a DVD ISO opens the Disc Home episode list first.")
                }

                Section {
                    Button {
                        TMDBService.shared.clearCache()
                        clearedCache = true
                    } label: {
                        Text(clearedCache ? "Show Metadata Cache Cleared" : "Clear Show Metadata Cache")
                    }
                } header: {
                    Text("Artwork & Metadata")
                } footer: {
                    Text("Show covers, episode titles, and summaries are fetched automatically from TVMaze and iTunes with no API key required.")
                }

                Section {
                    Button {
                        Task {
                            isScanningTVs = true
                            tvPushStatus = nil
                            tvPushIsError = false
                            let found = await authManager.scanForDriveStreamTVs()
                            discoveredTVs = found
                            if let first = found.first {
                                draftTVHost = first.ip
                            } else {
                                tvPushStatus = "No DriveStream TV found on port 8766. Enter the TV IP shown on screen."
                                tvPushIsError = true
                            }
                            isScanningTVs = false
                        }
                    } label: {
                        HStack {
                            Label(
                                isScanningTVs ? "Scanning Wi-Fi (:8766)…" : "Scan Wi-Fi for DriveStream TV",
                                systemImage: "tv.and.mediabox"
                            )
                            if isScanningTVs {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isScanningTVs || isPushingTVLogin)

                    if !discoveredTVs.isEmpty {
                        ForEach(discoveredTVs) { tv in
                            Button {
                                draftTVHost = tv.ip
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(tv.device) (\(tv.ip))")
                                            .foregroundStyle(.primary)
                                        Text(tv.signedIn ? "Already signed in" : "Waiting for login push")
                                            .font(.caption)
                                            .foregroundStyle(tv.signedIn ? Color.green : Color.secondary)
                                    }
                                    Spacer()
                                    if draftTVHost == tv.ip {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.blue)
                                    }
                                }
                            }
                        }
                    }

                    TextField("TV IP (e.g. 192.168.1.181)", text: $draftTVHost)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        Task {
                            isPushingTVLogin = true
                            tvPushStatus = nil
                            tvPushIsError = false
                            do {
                                let status = try await authManager.pushLoginToTV(host: draftTVHost)
                                tvPushStatus = status
                                tvPushIsError = false
                            } catch {
                                tvPushStatus = error.localizedDescription
                                tvPushIsError = true
                            }
                            isPushingTVLogin = false
                        }
                    } label: {
                        HStack {
                            Label(
                                isPushingTVLogin ? "Pushing Login to TV…" : "Push Login to TV",
                                systemImage: "iphone.and.arrow.forward"
                            )
                            .fontWeight(.semibold)
                            if isPushingTVLogin {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(!authManager.isAuthenticated || isPushingTVLogin || draftTVHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button {
                        Task {
                            do {
                                let code = try await authManager.exportSessionCode()
                                UIPasteboard.general.string = code
                                copiedSessionCode = true
                                tvPushStatus = "Session Code copied to clipboard."
                                tvPushIsError = false
                            } catch {
                                tvPushStatus = error.localizedDescription
                                tvPushIsError = true
                            }
                        }
                    } label: {
                        Label(
                            copiedSessionCode ? "Session Code Copied ✓" : "Copy Session Code",
                            systemImage: "doc.on.doc"
                        )
                    }
                    .disabled(!authManager.isAuthenticated)

                    if let tvPushStatus {
                        Text(tvPushStatus)
                            .font(.caption)
                            .foregroundStyle(tvPushIsError ? .red : .green)
                    }
                } header: {
                    Text("Sign In My TV (Shield / Fire TV)")
                } footer: {
                    Text("Push your active iPhone Google login straight to Nvidia Shield or Fire TV over Wi-Fi (:8766), or copy a Session Code to paste at http://<tv-ip>:8766.")
                }

                Section("Account") {
                    Text(authManager.tokenDiagnostics)
                        .font(.caption)
                        .foregroundStyle(authManager.lastRefreshError == nil ? Color.secondary : Color.orange)
                        .textSelection(.enabled)

                    if authManager.isAuthenticated {
                        Button(role: .destructive) {
                            authManager.signOut()
                            dismiss()
                        } label: {
                            Text("Sign Out of Google")
                        }
                    } else {
                        Button {
                            dismiss()
                            Task { await authManager.signIn() }
                        } label: {
                            Text("Sign in with Google")
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmedFolder = draftFolderID.trimmingCharacters(in: .whitespacesAndNewlines)
                        let changed = trimmedFolder != folderID || clearedCache
                        syncManager.peerHost = draftPeerHost
                        if SyncManager.cleanHost(draftSoulseekHost) != syncManager.soulseekBridgeHost {
                            Task { await soulseek.setManualBridgeHost(draftSoulseekHost) }
                        }
                        folderID = trimmedFolder
                        dismiss()
                        if changed {
                            onSaveOrChange()
                        }
                    }
                }
            }
            .onAppear {
                draftFolderID = folderID
                draftPeerHost = syncManager.peerHost
                draftSoulseekHost = syncManager.soulseekBridgeHost
            }
        }
    }
}

// MARK: - Shared Thumbnail Loader

struct RemoteThumbnailView: View {
    let url: URL?
    let fallbackSymbol: String

    var body: some View {
        if let url {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFill()
                case .failure:
                    placeholder
                case .empty:
                    ZStack {
                        placeholder
                        ProgressView()
                            .controlSize(.small)
                    }
                @unknown default:
                    placeholder
                }
            }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        ZStack {
            Color.white.opacity(0.08)
            Image(systemName: fallbackSymbol)
                .font(.title2)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Web Links Card & Editor Sheet

private struct SavedLinkCard: View {
    let link: SavedLink

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.blue.opacity(0.18))
                        .frame(width: 40, height: 40)
                    Image(systemName: "globe")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.blue)
                        .frame(width: 40, height: 40)
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 14))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .blue)
                        .offset(x: 4, y: 4)
                }

                Spacer()

                Image(systemName: "shield.lefthalf.filled")
                    .font(.caption)
                    .foregroundStyle(.green.opacity(0.9))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(link.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(link.displayDomain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(14)
        .frame(width: 192, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct LinkEditorSheet: View {
    let existingLink: SavedLink?
    let onSave: (String, String) -> Void
    let onSaveAndOpen: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var urlString: String

    init(
        existingLink: SavedLink?,
        onSave: @escaping (String, String) -> Void,
        onSaveAndOpen: @escaping (String, String) -> Void
    ) {
        self.existingLink = existingLink
        self.onSave = onSave
        self.onSaveAndOpen = onSaveAndOpen
        _title = State(initialValue: existingLink?.title ?? "")
        _urlString = State(initialValue: existingLink?.urlString ?? "")
    }

    private var normalizedURL: URL? {
        SavedLinksManager.validURL(from: urlString)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title (optional)", text: $title)
                        .submitLabel(.next)

                    TextField("URL (e.g. example.com)", text: $urlString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.done)
                } header: {
                    Text("Website")
                } footer: {
                    if let normalizedURL {
                        Text("Opens \(normalizedURL.absoluteString) with 3-layer ad & popup blocking.")
                    } else {
                        Text("Enter any website domain or URL (https:// is added automatically).")
                    }
                }

                Section {
                    Button {
                        onSaveAndOpen(title, urlString)
                        dismiss()
                    } label: {
                        HStack {
                            Spacer()
                            Label("Save & Open", systemImage: "play.fill")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .listRowBackground(normalizedURL != nil ? Color.blue : Color.blue.opacity(0.35))
                    .foregroundStyle(.white)
                    .disabled(normalizedURL == nil)

                    Button {
                        onSave(title, urlString)
                        dismiss()
                    } label: {
                        HStack {
                            Spacer()
                            Text("Save")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(normalizedURL == nil)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.05, green: 0.05, blue: 0.08).ignoresSafeArea())
            .navigationTitle(existingLink == nil ? "Add Link" : "Edit Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
