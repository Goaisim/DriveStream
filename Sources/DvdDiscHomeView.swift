import SwiftUI

struct DvdDiscHomeView: View {
    let item: MediaItem
    let onClose: () -> Void

    @ObservedObject private var playbackStore = PlaybackStore.shared
    @ObservedObject private var proxy = LocalStreamProxy.shared
    @AppStorage("dvd_open_to_start_menu") private var openDvdToStartMenu = false

    @State private var catalog: DvdDiscCatalog?
    @State private var discMenus: DvdDiscMenus?
    @State private var tvMazeEpisodes: [Int: TMDBMetadata] = [:]
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var activePlayback: ActivePlayback?
    @State private var showDvdMenu = false
    @State private var pendingPgcAfterMenuClose: DvdPgcItem?
    @State private var didAutoOpenMenu = false
    @State private var fallbackTitles: [IsoTitleSet] = []

    private var discHeaderTitle: String {
        if let disc = item.discLabel, !disc.isEmpty {
            return "\(item.showTitle) • \(disc)"
        }
        return item.showTitle
    }

    private var seasonForTvMaze: Int? {
        if let s = item.parsed.season { return s }
        if let disc = item.discLabel?.lowercased(), disc == "disc 1" || disc.hasSuffix("• disc 1") {
            return 1
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.04, green: 0.04, blue: 0.06).ignoresSafeArea()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        headerBanner

                        if isLoading {
                            loadingCard
                        } else if let errorMessage {
                            errorCard(errorMessage)
                        } else if let catalog, !catalog.isEmpty {
                            actionRow(catalog: catalog)

                            if !catalog.episodes.isEmpty {
                                sectionHeader("Episodes (\(catalog.episodes.count))")
                                ForEach(catalog.episodes) { pgc in
                                    pgcCard(pgc: pgc, catalog: catalog, isEpisode: true)
                                }
                            }

                            if !catalog.extras.isEmpty {
                                sectionHeader("Extras & Promos (\(catalog.extras.count))")
                                ForEach(catalog.extras) { pgc in
                                    pgcCard(pgc: pgc, catalog: catalog, isEpisode: false)
                                }
                            }
                        } else {
                            fallbackSection
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("Disc Home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        LocalStreamProxy.shared.clearCache()
                        onClose()
                    }
                }
            }
            .task {
                await loadDisc()
            }
            .fullScreenCover(item: $activePlayback) { playback in
                VideoPlayerView(
                    episodes: playback.episodes,
                    initialEpisode: playback.initialEpisode,
                    engine: playback.engine,
                    clearProxyOnClose: false
                )
            }
            .fullScreenCover(isPresented: $showDvdMenu, onDismiss: {
                if let pending = pendingPgcAfterMenuClose, let catalog {
                    pendingPgcAfterMenuClose = nil
                    launchCatalog(catalog: catalog, startingAt: pending)
                }
            }) {
                if let menus = discMenus, let startMenu = menus.startMenu {
                    DvdMenuPlayerView(
                        fileId: item.file.effectiveId,
                        discTitle: discHeaderTitle,
                        catalog: catalog ?? DvdDiscCatalog(fileId: item.file.effectiveId, primaryVts: nil, episodes: [], playAllPgc: nil, extras: []),
                        menus: menus,
                        initialMenu: startMenu,
                        onSelectPgc: { pgc in
                            pendingPgcAfterMenuClose = pgc
                            showDvdMenu = false
                        },
                        onClose: {
                            showDvdMenu = false
                        }
                    )
                }
            }
        }
    }

    private var headerBanner: some View {
        HStack(alignment: .top, spacing: 14) {
            Color.white.opacity(0.08)
                .frame(width: 96, height: 144)
                .overlay {
                    RemoteThumbnailView(url: item.posterURL, fallbackSymbol: "opticaldisc")
                        .aspectRatio(2 / 3, contentMode: .fill)
                }
                .frame(width: 96, height: 144)
                .clipped()
                .cornerRadius(12)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("DVD ISO")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.92))
                        .clipShape(Capsule())
                    if let size = item.file.formattedSize {
                        Text(size)
                            .font(.caption)
                            .foregroundStyle(Color.gray)
                    }
                }

                Text(discHeaderTitle)
                    .font(.title3.bold())
                    .foregroundStyle(Color.white)
                    .lineLimit(2)

                if let overview = item.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption)
                        .foregroundStyle(Color.gray)
                        .lineLimit(4)
                } else {
                    Text(item.file.name)
                        .font(.caption2)
                        .foregroundStyle(Color.gray)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
    }

    private var loadingCard: some View {
        HStack(spacing: 12) {
            ProgressView().tint(Color.white)
            VStack(alignment: .leading, spacing: 2) {
                Text("Scanning DVD .IFO tables…")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.white)
                Text(proxy.lastStatus)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.gray)
            }
            Spacer()
        }
        .padding(16)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Could not read DVD ISO", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.yellow)
            Text(message)
                .font(.caption)
                .foregroundStyle(Color.gray)
            Button("Retry") {
                Task { await loadDisc() }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.red.opacity(0.18))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func actionRow(catalog: DvdDiscCatalog) -> some View {
        HStack(spacing: 12) {
            if !catalog.episodes.isEmpty {
                Button {
                    launchCatalog(catalog: catalog, startingAt: catalog.episodes[0])
                } label: {
                    Label("Play All", systemImage: "play.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            if discMenus?.startMenu != nil {
                Button {
                    showDvdMenu = true
                } label: {
                    Label("DVD Start Menu", systemImage: "opticaldisc.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.orange.opacity(0.92))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.headline)
            .foregroundStyle(Color.white)
            .padding(.top, 4)
    }

    private func pgcCard(pgc: DvdPgcItem, catalog: DvdDiscCatalog, isEpisode: Bool) -> some View {
        let epMeta = isEpisode ? pgc.episodeNumber.flatMap { tvMazeEpisodes[$0] } : nil
        let progress = playbackStore.progress(for: progressKey(for: pgc))
        let hasCommentary = pgc.audioStreams.contains(where: \.isCommentary)

        return Button {
            launchCatalog(catalog: catalog, startingAt: pgc)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isEpisode ? Color.orange.opacity(0.2) : Color.blue.opacity(0.18))
                            .frame(width: 52, height: 52)
                        Image(systemName: isEpisode ? "play.rectangle.fill" : "sparkles.tv")
                            .font(.title3)
                            .foregroundStyle(isEpisode ? Color.orange : Color.blue)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(primaryLabel(pgc: pgc, isEpisode: isEpisode, epMeta: epMeta))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.white)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }

                        HStack(spacing: 6) {
                            Text(pgc.formattedDuration)
                                .font(.caption.monospacedDigit().bold())
                                .foregroundStyle(Color.orange)
                            if pgc.chapters.count > 1 {
                                Text("• \(pgc.chapters.count) ch")
                                    .font(.caption2)
                                    .foregroundStyle(Color.gray)
                            }
                            Text("• \(pgc.formattedSize)")
                                .font(.caption2)
                                .foregroundStyle(Color.gray)
                            if hasCommentary {
                                Text("• Commentary")
                                    .font(.caption2.bold())
                                    .foregroundStyle(Color.blue)
                            }
                        }

                        if let overview = epMeta?.overview, !overview.isEmpty {
                            Text(overview)
                                .font(.caption2)
                                .foregroundStyle(Color.gray)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        } else if !isEpisode {
                            Text(String(format: "VTS %02d • PGC %d", pgc.vtsNumber, pgc.pgcIndex))
                                .font(.caption2)
                                .foregroundStyle(Color.gray)
                        }
                    }

                    Spacer(minLength: 0)
                }

                if let progress, progress.isInProgress {
                    ProgressView(value: progress.fraction)
                        .tint(Color.orange)
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var fallbackSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No .IFO episode tables found. Direct VOB titles:")
                .font(.caption)
                .foregroundStyle(Color.gray)
            ForEach(fallbackTitles) { title in
                Button {
                    launchFallbackTitle(title)
                } label: {
                    HStack {
                        Image(systemName: "opticaldisc")
                            .foregroundStyle(Color.orange)
                        Text(title.displayName)
                            .foregroundStyle(Color.white)
                        Spacer()
                        Text(title.formattedSize)
                            .font(.caption)
                            .foregroundStyle(Color.gray)
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            if fallbackTitles.isEmpty {
                Button("Open Raw Disc Stream") {
                    let ep = PlayerEpisode(
                        id: item.file.effectiveId,
                        title: discHeaderTitle,
                        shortTitle: item.file.name,
                        subtitle: item.file.formattedSize,
                        episodeCode: item.discLabel,
                        stillURL: item.stillURL,
                        prefersVLC: true,
                        isIso: true
                    )
                    activePlayback = ActivePlayback(id: ep.id, episodes: [ep], initialEpisode: ep, engine: .vlc)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func primaryLabel(pgc: DvdPgcItem, isEpisode: Bool, epMeta: TMDBMetadata?) -> String {
        if isEpisode, let epNum = pgc.episodeNumber {
            if let title = epMeta?.episodeTitle, !title.isEmpty {
                return "Episode \(epNum) • \(title)"
            }
            return "Episode \(epNum)"
        }
        let extraIdx = (catalog?.extras.firstIndex(where: { $0.id == pgc.id }) ?? 0) + 1
        return "Extra / Promo \(extraIdx)"
    }

    private func progressKey(for pgc: DvdPgcItem) -> String {
        "\(item.file.effectiveId)#vts\(pgc.vtsNumber)pgc\(pgc.pgcIndex)"
    }

    private func loadDisc() async {
        isLoading = true
        errorMessage = nil
        do {
            async let catalogTask = LocalStreamProxy.shared.scanDiscCatalog(fileId: item.file.effectiveId)
            let season = seasonForTvMaze
            async let tvMazeTask: [Int: TMDBMetadata] = season != nil
                ? TMDBService.shared.seasonEpisodes(forShowTitle: item.showTitle, season: season!)
                : [:]
            let (scanned, matched) = try await (catalogTask, tvMazeTask)
            catalog = scanned
            tvMazeEpisodes = matched
            discMenus = try? await LocalStreamProxy.shared.scanDiscMenus(
                fileId: item.file.effectiveId,
                primaryVts: scanned.primaryVts
            )
            if scanned.isEmpty {
                fallbackTitles = (try? await LocalStreamProxy.shared.scanIsoTitles(fileId: item.file.effectiveId)) ?? []
            }
            isLoading = false
            if openDvdToStartMenu && !didAutoOpenMenu && discMenus?.startMenu != nil {
                didAutoOpenMenu = true
                showDvdMenu = true
            }
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    private func makePlayerEpisode(from pgc: DvdPgcItem, catalog: DvdDiscCatalog, isEpisode: Bool) -> PlayerEpisode {
        let epMeta = isEpisode ? pgc.episodeNumber.flatMap { tvMazeEpisodes[$0] } : nil
        let label = primaryLabel(pgc: pgc, isEpisode: isEpisode, epMeta: epMeta)
        let url = LocalStreamProxy.shared.virtualPgcURL(
            for: item.file.effectiveId,
            vtsNumber: pgc.vtsNumber,
            pgcIndex: pgc.pgcIndex
        )
        return PlayerEpisode(
            id: progressKey(for: pgc),
            title: "\(discHeaderTitle) • \(label)",
            shortTitle: label,
            subtitle: "\(pgc.formattedDuration) • \(pgc.formattedSize)",
            episodeCode: isEpisode ? pgc.episodeNumber.map { "Ep \($0)" } : "Extra",
            stillURL: epMeta?.stillURL ?? item.stillURL,
            prefersVLC: true,
            isIso: true,
            customStreamURL: url,
            knownDuration: pgc.durationSeconds,
            dvdChapters: pgc.chapters,
            dvdAudioStreams: pgc.audioStreams,
            isPgcVirtualStream: true
        )
    }

    private func launchCatalog(catalog: DvdDiscCatalog, startingAt target: DvdPgcItem) {
        let queue = catalog.episodes.map { makePlayerEpisode(from: $0, catalog: catalog, isEpisode: true) }
            + catalog.extras.map { makePlayerEpisode(from: $0, catalog: catalog, isEpisode: false) }
        let targetId = progressKey(for: target)
        guard let initial = queue.first(where: { $0.id == targetId }) else { return }
        activePlayback = ActivePlayback(id: initial.id, episodes: queue, initialEpisode: initial, engine: .vlc)
    }

    private func launchFallbackTitle(_ title: IsoTitleSet) {
        let url = LocalStreamProxy.shared.virtualVobURL(for: item.file.effectiveId, vtsNumber: title.vtsNumber)
        let ep = PlayerEpisode(
            id: "\(item.file.effectiveId)#vts\(title.vtsNumber)",
            title: "\(discHeaderTitle) • \(title.displayName)",
            shortTitle: title.displayName,
            subtitle: title.formattedSize,
            episodeCode: title.displayName,
            stillURL: item.stillURL,
            prefersVLC: true,
            isIso: true,
            customStreamURL: url,
            isPgcVirtualStream: true
        )
        activePlayback = ActivePlayback(id: ep.id, episodes: [ep], initialEpisode: ep, engine: .vlc)
    }
}
