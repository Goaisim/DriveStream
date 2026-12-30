import AVFoundation
import MobileVLCKit
import SwiftUI
import UIKit

private final class MenuVideoSurfaceView: UIView {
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

@MainActor
private final class DvdMenuPlayerViewModel: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()
    let surfaceView = MenuVideoSurfaceView()

    @Published var currentMenu: DvdMenuPgc
    @Published var isLoading = true
    @Published var isPlaying = false
    @Published var statusMessage = "Loading DVD menu…"
    @Published var errorMessage: String?
    @Published var toastMessage: String?

    let fileId: String
    let menus: DvdDiscMenus
    private var didStop = false
    private var isBackgrounded = false
    private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []

    init(fileId: String, menus: DvdDiscMenus, initialMenu: DvdMenuPgc) {
        self.fileId = fileId
        self.menus = menus
        self.currentMenu = initialMenu
        super.init()
        player.drawable = surfaceView
        player.delegate = self
        installLifecycleObservers()
    }

    deinit {
        let tokens = lifecycleObservers
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func start() async {
        guard !didStop else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Continue on simulator
        }
        let port = await LocalStreamProxy.shared.ensureReady()
        guard !didStop else { return }
        loadMenu(currentMenu, port: port)
    }

    func switchMenu(_ menu: DvdMenuPgc) {
        guard !didStop else { return }
        currentMenu = menu
        loadMenu(menu, port: Int(LocalStreamProxy.port))
    }

    private func loadMenu(_ menu: DvdMenuPgc, port: Int) {
        guard let url = LocalStreamProxy.shared.virtualMenuURL(
            for: fileId,
            vtsNumber: menu.vtsNumber,
            menuPgcIndex: menu.menuPgcIndex,
            port: port
        ) else {
            isLoading = false
            errorMessage = "Could not build menu stream URL."
            return
        }
        isLoading = true
        errorMessage = nil
        statusMessage = "Loading \(menu.roleLabel)…"

        player.delegate = nil
        player.stop()
        let media = VLCMedia(url: url)
        media.addOptions(["network-caching": 1000])
        player.drawable = surfaceView
        player.delegate = self
        player.media = media
        player.play()
    }

    func togglePlayPause() {
        if player.isPlaying {
            player.pause()
            isPlaying = false
        } else {
            try? AVAudioSession.sharedInstance().setActive(true)
            player.audio?.isMuted = false
            player.play()
            isPlaying = true
        }
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
    }

    func handleBackgroundTransition() {
        guard !didStop else { return }
        isBackgrounded = true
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

    func stopAndCleanup() {
        guard !didStop else { return }
        didStop = true
        removeLifecycleObservers()
        player.delegate = nil
        player.pause()
        player.stop()
        player.drawable = nil
        player.media = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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

    // MARK: - VLCMediaPlayerDelegate

    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        Task { @MainActor [weak self] in
            guard let self, !self.didStop else { return }
            switch self.player.state {
            case .playing:
                if self.isBackgrounded {
                    self.player.pause()
                    self.player.audio?.isMuted = true
                    self.isPlaying = false
                } else {
                    self.isLoading = false
                    self.isPlaying = true
                }
            case .paused:
                self.isLoading = false
                self.isPlaying = false
            case .ended:
                // Loop animated DVD menu clip seamlessly while active.
                if !self.isBackgrounded {
                    self.loadMenu(self.currentMenu, port: Int(LocalStreamProxy.port))
                }
            case .error:
                self.isLoading = false
                self.isPlaying = false
                self.errorMessage = "Could not play menu VOB stream. Use the quick bar below to pick an episode."
            default:
                break
            }
        }
    }
}

private struct MenuSurfaceRepresentable: UIViewRepresentable {
    let surfaceView: MenuVideoSurfaceView
    func makeUIView(context: Context) -> MenuVideoSurfaceView { surfaceView }
    func updateUIView(_ uiView: MenuVideoSurfaceView, context: Context) {}
}

struct DvdMenuPlayerView: View {
    let fileId: String
    let discTitle: String
    let catalog: DvdDiscCatalog
    let menus: DvdDiscMenus
    let initialMenu: DvdMenuPgc
    let onSelectPgc: (DvdPgcItem) -> Void
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var viewModel: DvdMenuPlayerViewModel
    @State private var showOutlines = true
    @State private var showQuickBar = true
    @State private var showMenuPicker = false
    @State private var showExtrasPicker = false

    init(
        fileId: String,
        discTitle: String,
        catalog: DvdDiscCatalog,
        menus: DvdDiscMenus,
        initialMenu: DvdMenuPgc,
        onSelectPgc: @escaping (DvdPgcItem) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.fileId = fileId
        self.discTitle = discTitle
        self.catalog = catalog
        self.menus = menus
        self.initialMenu = initialMenu
        self.onSelectPgc = onSelectPgc
        self.onClose = onClose
        _viewModel = StateObject(wrappedValue: DvdMenuPlayerViewModel(
            fileId: fileId,
            menus: menus,
            initialMenu: initialMenu
        ))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            MenuSurfaceRepresentable(surfaceView: viewModel.surfaceView)
                .ignoresSafeArea()

            // Scaled transparent DVD menu button hitboxes aligned to the aspect-fit frame.
            GeometryReader { geo in
                let fit = aspectFitRect(
                    container: geo.size,
                    videoAspect: CGFloat(720.0 / Double(max(viewModel.currentMenu.frameHeight, 1)))
                )
                ForEach(viewModel.currentMenu.buttons) { btn in
                    let bx = fit.minX + CGFloat(btn.normX) * fit.width
                    let by = fit.minY + CGFloat(btn.normY) * fit.height
                    let bw = max(CGFloat(btn.normW) * fit.width, 28)
                    let bh = max(CGFloat(btn.normH) * fit.height, 24)
                    Button {
                        handleButtonTap(btn)
                    } label: {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(showOutlines ? Color.orange.opacity(0.12) : Color.white.opacity(0.001))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(showOutlines ? Color.orange.opacity(0.75) : Color.clear, lineWidth: 1.5)
                            )
                            .overlay(alignment: .topLeading) {
                                if showOutlines {
                                    Text("\(btn.index)")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Color.white)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.85))
                                        .clipShape(Capsule())
                                        .padding(2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .frame(width: bw, height: bh)
                    .position(x: bx + bw / 2, y: by + bh / 2)
                }
            }
            .ignoresSafeArea()

            if viewModel.isLoading && viewModel.errorMessage == nil {
                VStack(spacing: 10) {
                    ProgressView().tint(Color.white)
                    Text(viewModel.statusMessage)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.white)
                }
                .padding(16)
                .background(Color.black.opacity(0.72))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .allowsHitTesting(false)
            }

            if let toast = viewModel.toastMessage {
                Text(toast)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.82))
                    .clipShape(Capsule())
                    .allowsHitTesting(false)
            }

            // Top bar + collapsible bottom quick-bar
            VStack {
                topBar
                Spacer()
                if let err = viewModel.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Color.yellow)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.75))
                        .clipShape(Capsule())
                        .padding(.bottom, 6)
                }
                if showQuickBar {
                    quickBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { showQuickBar = true }
                        } label: {
                            Label("Quick Bar", systemImage: "chevron.up.circle.fill")
                                .font(.caption.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.72))
                                .clipShape(Capsule())
                        }
                        .padding(.trailing, 14)
                        .padding(.bottom, 12)
                    }
                }
            }
        }
        .statusBarHidden(true)
        .confirmationDialog("Switch Menu Screen", isPresented: $showMenuPicker, titleVisibility: .visible) {
            ForEach(menus.menus) { menu in
                let prefix = menu.id == viewModel.currentMenu.id ? "✓ " : ""
                let btnTag = menu.buttons.isEmpty ? "" : " (\(menu.buttons.count) btn)"
                Button("\(prefix)VTS \(menu.vtsNumber) • \(menu.roleLabel)\(btnTag)") {
                    viewModel.switchMenu(menu)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Extras & Promos", isPresented: $showExtrasPicker, titleVisibility: .visible) {
            ForEach(Array(catalog.extras.enumerated()), id: \.element.id) { idx, extra in
                Button("Extra \(idx + 1) (\(extra.formattedDuration))") {
                    viewModel.stopAndCleanup()
                    onSelectPgc(extra)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task {
            await viewModel.start()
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
            viewModel.stopAndCleanup()
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.stopAndCleanup()
                onClose()
            } label: {
                Label("List View", systemImage: "list.bullet")
                    .font(.caption.bold())
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.68))
                    .clipShape(Capsule())
            }

            Text("\(discTitle) • \(viewModel.currentMenu.roleLabel)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.white)
                .lineLimit(1)

            Spacer()

            if !viewModel.isPlaying {
                Button {
                    viewModel.togglePlayPause()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.caption)
                        .foregroundStyle(Color.white)
                        .padding(8)
                        .background(Color.orange.opacity(0.85))
                        .clipShape(Circle())
                }
            }

            Button {
                showOutlines.toggle()
            } label: {
                Image(systemName: showOutlines ? "viewfinder.circle.fill" : "viewfinder.circle")
                    .font(.subheadline)
                    .foregroundStyle(Color.white)
                    .padding(8)
                    .background(showOutlines ? Color.orange.opacity(0.85) : Color.black.opacity(0.62))
                    .clipShape(Circle())
            }
            .accessibilityLabel("Toggle button outlines")

            if menus.menus.count > 1 {
                Button {
                    showMenuPicker = true
                } label: {
                    Image(systemName: "rectangle.stack.fill")
                        .font(.subheadline)
                        .foregroundStyle(Color.white)
                        .padding(8)
                        .background(Color.black.opacity(0.62))
                        .clipShape(Circle())
                }
                .accessibilityLabel("Switch menu screen")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
    }

    private var quickBar: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let first = catalog.episodes.first {
                        Button {
                            viewModel.stopAndCleanup()
                            onSelectPgc(first)
                        } label: {
                            Label("Play All", systemImage: "play.fill")
                                .font(.caption.bold())
                                .foregroundStyle(Color.black)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color.white)
                                .clipShape(Capsule())
                        }
                    }

                    ForEach(catalog.episodes) { ep in
                        Button {
                            viewModel.stopAndCleanup()
                            onSelectPgc(ep)
                        } label: {
                            Text("Ep \(ep.episodeNumber ?? (ep.pgcIndex + 1))")
                                .font(.caption.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .background(Color.orange.opacity(0.82))
                                .clipShape(Capsule())
                        }
                    }

                    if !catalog.extras.isEmpty {
                        Button {
                            showExtrasPicker = true
                        } label: {
                            Text("Extras (\(catalog.extras.count))")
                                .font(.caption.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .background(Color.blue.opacity(0.78))
                                .clipShape(Capsule())
                        }
                    }

                    if menus.menus.count > 1 {
                        Button {
                            showMenuPicker = true
                        } label: {
                            Text("Switch Menu")
                                .font(.caption.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.18))
                                .clipShape(Capsule())
                        }
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showQuickBar = false }
                    } label: {
                        Image(systemName: "chevron.down.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Color.gray)
                            .padding(.horizontal, 6)
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.72))
    }

    private func handleButtonTap(_ button: DvdMenuButton) {
        switch button.action {
        case .linkMenuPgc(let pgcIndex):
            if let next = menus.menus.first(where: {
                $0.vtsNumber == viewModel.currentMenu.vtsNumber && $0.menuPgcIndex == pgcIndex
            }) {
                viewModel.switchMenu(next)
            } else {
                showQuickBar = true
                viewModel.showToast("Submenu not found — use quick bar")
            }

        case .jumpVtsTitle(let titleNum):
            let idx = titleNum - 1
            if idx >= 0 && idx < catalog.episodes.count {
                viewModel.stopAndCleanup()
                onSelectPgc(catalog.episodes[idx])
            } else if let match = catalog.episodes.first(where: {
                $0.vtsNumber == viewModel.currentMenu.vtsNumber && $0.pgcIndex == idx
            }) {
                viewModel.stopAndCleanup()
                onSelectPgc(match)
            } else {
                showQuickBar = true
                viewModel.showToast("Button → Title \(titleNum) — pick episode below")
            }

        case .jumpGlobalTitle(let tt):
            if let ptr = menus.titleTable.first(where: { $0.globalTitle == tt }) {
                let candidates = (catalog.episodes + catalog.extras).filter { $0.vtsNumber == ptr.vtsNumber }
                let idx = ptr.vtsTitleNumber - 1
                if idx >= 0 && idx < candidates.count {
                    viewModel.stopAndCleanup()
                    onSelectPgc(candidates[idx])
                    return
                }
            }
            if tt - 1 >= 0 && tt - 1 < catalog.episodes.count {
                viewModel.stopAndCleanup()
                onSelectPgc(catalog.episodes[tt - 1])
            } else {
                showQuickBar = true
                viewModel.showToast("Button → Global Title \(tt) — pick episode below")
            }

        case .jumpRootMenu(let targetVts):
            let chosen = targetVts.flatMap { vts in
                menus.menus.first(where: { $0.vtsNumber == vts && $0.menuType == 0x03 })
            } ?? menus.startMenu
            if let chosen {
                viewModel.switchMenu(chosen)
            }

        case .linkCell, .unknown:
            withAnimation(.easeInOut(duration: 0.2)) { showQuickBar = true }
            viewModel.showToast("Complex disc command — use quick bar below")
        }
    }

    private func aspectFitRect(container: CGSize, videoAspect: CGFloat) -> CGRect {
        guard container.width > 0, container.height > 0, videoAspect > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let containerAspect = container.width / container.height
        if containerAspect > videoAspect {
            let h = container.height
            let w = h * videoAspect
            return CGRect(x: (container.width - w) / 2, y: 0, width: w, height: h)
        } else {
            let w = container.width
            let h = w / videoAspect
            return CGRect(x: 0, y: (container.height - h) / 2, width: w, height: h)
        }
    }
}
