package com.drake.drivestream

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.KeyEvent
import android.view.WindowManager
import androidx.annotation.OptIn
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Album
import androidx.compose.material.icons.filled.Audiotrack
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ClosedCaption
import androidx.compose.material.icons.filled.Forward10
import androidx.compose.material.icons.filled.Gamepad
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowLeft
import androidx.compose.material.icons.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.List
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Replay10
import androidx.compose.material.icons.filled.SkipNext
import androidx.compose.material.icons.filled.SkipPrevious
import androidx.compose.material.icons.filled.Subtitles
import androidx.compose.material.icons.filled.SwapHoriz
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.delay
import okhttp3.OkHttpClient
import org.videolan.libvlc.LibVLC
import org.videolan.libvlc.Media
import org.videolan.libvlc.MediaPlayer
import org.videolan.libvlc.util.VLCVideoLayout
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

data class PlayerEpisode(
    val id: String,
    val title: String,
    val shortTitle: String,
    val subtitle: String?,
    val episodeCode: String?,
    val stillUrl: String?,
    val streamUrl: String? = null,
    val referer: String = "",
    val origin: String = "",
    val userAgent: String = "",
    val isLiveStream: Boolean = false,
    val isIso: Boolean = false,
    val isPgcVirtualStream: Boolean = false,
    val knownDurationSec: Double? = null,
    val dvdChapters: List<DvdChapter> = emptyList(),
    val dvdAudioStreams: List<DvdAudioStream> = emptyList(),
    val clearProxyOnClose: Boolean = true
)

private data class VlcTitleOption(
    val index: Int,
    val name: String,
    val durationMs: Long,
    val isMenu: Boolean
)

private data class VlcChapterOption(
    val index: Int,
    val name: String,
    val timeOffsetMs: Long,
    val durationMs: Long
)

private data class VlcTrackOption(
    val id: Int,
    val name: String
)

private enum class DriveVideoEngine(val label: String) {
    VLC("VLC"),
    EXOPLAYER("ExoPlayer")
}

@OptIn(UnstableApi::class)
@Composable
fun VlcPlayerScreen(
    episodes: List<PlayerEpisode>,
    initialEpisode: PlayerEpisode,
    onClose: () -> Unit
) {
    val context = LocalContext.current
    val mainHandler = remember { Handler(Looper.getMainLooper()) }
    val proxy = remember(context) { LocalStreamProxy.getInstance(context).also { it.ensureStarted() } }
    val proxyStatus by proxy.lastProxyStatus.collectAsState()
    val playbackStore = remember(context) { PlaybackStore.getInstance(context) }
    val syncManager = remember(context) { SyncManager.getInstance(context) }
    val driveSettings = remember(context) { DriveSettings.getInstance(context) }
    val audioDelayMs by driveSettings.audioDelayMs.collectAsState()

    val queue = remember(episodes, initialEpisode) {
        episodes.ifEmpty { listOf(initialEpisode) }
    }

    var currentEpisode by remember { mutableStateOf(initialEpisode) }
    var activeEngine by remember { mutableStateOf(DriveVideoEngine.VLC) }
    var activeExoPlayer by remember { mutableStateOf<ExoPlayer?>(null) }
    var exoCaptionsEnabled by remember { mutableStateOf(false) }
    var pendingResumeSec by remember { mutableStateOf<Double?>(null) }

    var isLoading by remember { mutableStateOf(true) }
    var isPlaying by remember { mutableStateOf(false) }
    var currentTimeSec by remember { mutableDoubleStateOf(0.0) }
    var durationSec by remember { mutableDoubleStateOf(initialEpisode.knownDurationSec ?: 0.0) }
    var vlcLengthMs by remember { mutableLongStateOf(0L) }
    var isScrubbing by remember { mutableStateOf(false) }
    var scrubPositionSec by remember { mutableDoubleStateOf(0.0) }
    var statusMessage by remember { mutableStateOf("Opening stream…") }
    var errorMessage by remember { mutableStateOf<String?>(null) }

    var audioTracks by remember { mutableStateOf<List<VlcTrackOption>>(emptyList()) }
    var subtitleTracks by remember { mutableStateOf<List<VlcTrackOption>>(emptyList()) }
    var currentAudioTrackId by remember { mutableIntStateOf(-1) }
    var currentSubtitleTrackId by remember { mutableIntStateOf(-1) }
    var preferredSubtitleTrackId by remember { mutableIntStateOf(-1) }

    var userToggledSubtitles by remember { mutableStateOf(false) }
    var didDisableInitialSubtitles by remember { mutableStateOf(false) }
    var didStartInitialPlayback by remember { mutableStateOf(false) }
    var isPlayerDisposed by remember { mutableStateOf(false) }
    var didAttemptResume by remember { mutableStateOf(false) }
    var seekIgnoreUntilMs by remember { mutableLongStateOf(0L) }
    var lastSavedAtMs by remember { mutableLongStateOf(0L) }

    var showHud by remember { mutableStateOf(!(initialEpisode.isIso && !initialEpisode.isPgcVirtualStream)) }
    var hudInteractionTick by remember { mutableIntStateOf(0) }
    var skipFeedback by remember { mutableStateOf<String?>(null) }
    var skipFeedbackTick by remember { mutableIntStateOf(0) }

    var isDvdMenuMode by remember { mutableStateOf(initialEpisode.isIso && !initialEpisode.isPgcVirtualStream) }
    var showDvdModeBanner by remember { mutableStateOf(initialEpisode.isIso && !initialEpisode.isPgcVirtualStream) }
    var dvdBannerTick by remember { mutableIntStateOf(if (initialEpisode.isIso && !initialEpisode.isPgcVirtualStream) 1 else 0) }
    var showDvdRemotePad by remember { mutableStateOf(false) }
    var showDiscTitlesDrawer by remember { mutableStateOf(false) }
    var dvdTitles by remember { mutableStateOf<List<VlcTitleOption>>(emptyList()) }
    var dvdChapters by remember { mutableStateOf<List<VlcChapterOption>>(emptyList()) }
    var currentTitleIndex by remember { mutableIntStateOf(-1) }
    var currentChapterIndex by remember { mutableIntStateOf(-1) }
    var selectedDrawerTitleIndex by remember { mutableIntStateOf(-1) }

    var showEpisodeDrawer by remember { mutableStateOf(false) }
    var showAudioDialog by remember { mutableStateOf(false) }
    var showSubtitleDialog by remember { mutableStateOf(false) }

    val playerRootFocusRequester = remember { FocusRequester() }
    val playPauseFocusRequester = remember { FocusRequester() }

    val exoOkHttpClient = remember {
        OkHttpClient.Builder()
            .connectTimeout(25, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.SECONDS)
            .followRedirects(true)
            .followSslRedirects(true)
            .build()
    }

    val libVlc = remember(context) {
        val needsDvdNav = queue.any { it.isIso && !it.isPgcVirtualStream } ||
            (initialEpisode.isIso && !initialEpisode.isPgcVirtualStream)
        LibVLC(
            context,
            arrayListOf(
                "--network-caching=${if (initialEpisode.isIso || queue.any { it.isIso }) 1500 else 1000}",
                "--file-caching=1000",
                "--clock-jitter=0",
                "--aout=android_audiotrack",
                "--no-sub-autodetect-file"
            ).apply {
                if (needsDvdNav) {
                    add("--dvdnav-menu")
                }
            }
        )
    }
    val mediaPlayer = remember(libVlc) { MediaPlayer(libVlc) }
    val vlcExecutor = remember(libVlc) {
        Executors.newSingleThreadExecutor { r ->
            Thread(r, "VLC-Control").apply { isDaemon = true }
        }
    }

    val currentIndex = queue.indexOfFirst { it.id == currentEpisode.id }
    val hasPrev = currentIndex > 0
    val hasNext = currentIndex in 0 until (queue.size - 1)
    val selectableSubtitles = subtitleTracks.filter { it.id != -1 }

    fun saveProgress(force: Boolean) {
        if (currentEpisode.isLiveStream) return
        if (currentTimeSec <= 0.0 && !force) return
        val now = System.currentTimeMillis()
        if (!force && now - lastSavedAtMs < 5_000L) return
        lastSavedAtMs = now
        playbackStore.save(currentEpisode.id, currentTimeSec, durationSec)
    }

    fun persistAndSyncProgress() {
        if (currentEpisode.isLiveStream) return
        saveProgress(force = true)
        syncManager.scheduleSyncAfterChange()
    }

    fun adjustAudioDelay(deltaMs: Long) {
        val next = (driveSettings.audioDelayMs.value + deltaMs).coerceIn(
            DriveSettings.MIN_AUDIO_DELAY_MS,
            DriveSettings.MAX_AUDIO_DELAY_MS
        )
        driveSettings.setAudioDelayMs(next)
        if (activeEngine == DriveVideoEngine.VLC) {
            runCatching { mediaPlayer.setAudioDelay(next * 1000L) }
        }
        val sign = if (next > 0) "+" else ""
        skipFeedback = "Audio Sync: $sign${next}ms"
        skipFeedbackTick += 1
        hudInteractionTick += 1
    }

    fun releaseActiveExoPlayer() {
        activeExoPlayer?.let { exo ->
            runCatching {
                exo.stop()
                exo.release()
            }
        }
        activeExoPlayer = null
    }

    fun seekTo(targetSec: Double) {
        if (!targetSec.isFinite()) return
        val upper = if (durationSec > 0.0) durationSec else maxOf(targetSec, currentTimeSec)
        val clamped = targetSec.coerceIn(0.0, upper)
        seekIgnoreUntilMs = System.currentTimeMillis() + 1_500L
        currentTimeSec = clamped
        val targetMs = (clamped * 1000.0).toLong().coerceAtLeast(0L)
        val exo = activeExoPlayer
        if (exo != null) {
            exo.seekTo(targetMs)
        } else if (vlcLengthMs > 0L) {
            // Never set BOTH mediaPlayer.position and mediaPlayer.time on MPEG-2 VOB streams.
            mediaPlayer.time = targetMs
        } else if (durationSec > 0.0) {
            mediaPlayer.position = (clamped / durationSec).toFloat().coerceIn(0f, 1f)
        }
    }

    fun skipBy(deltaSeconds: Double) {
        val totalMs = (durationSec * 1000.0).toLong().coerceAtLeast(0L)
        val rawTargetMs = ((currentTimeSec + deltaSeconds) * 1000.0).toLong()
        val targetMs = if (totalMs > 0L) rawTargetMs.coerceIn(0L, totalMs) else rawTargetMs.coerceAtLeast(0L)
        seekIgnoreUntilMs = System.currentTimeMillis() + 1_500L
        currentTimeSec = targetMs / 1000.0
        val exo = activeExoPlayer
        if (exo != null) {
            exo.seekTo(targetMs)
        } else {
            mediaPlayer.time = targetMs
        }
        skipFeedback = if (deltaSeconds < 0) "${deltaSeconds.toInt()}s" else "+${deltaSeconds.toInt()}s"
        skipFeedbackTick += 1
        hudInteractionTick += 1
    }

    fun togglePlayPause() {
        val exo = activeExoPlayer
        if (exo != null) {
            if (exo.isPlaying) {
                exo.pause()
                isPlaying = false
                persistAndSyncProgress()
            } else {
                exo.play()
                isPlaying = true
            }
        } else if (mediaPlayer.isPlaying) {
            mediaPlayer.pause()
            isPlaying = false
        } else {
            mediaPlayer.play()
            isPlaying = true
        }
        hudInteractionTick += 1
    }

    fun refreshTracks() {
        val dvdStreams = currentEpisode.dvdAudioStreams
        var ord = 0
        val aTracks = mediaPlayer.audioTracks?.map { t ->
            if (t.id != -1 && ord < dvdStreams.size) {
                val ifoLabel = dvdStreams[ord].displayLabel
                ord += 1
                val label = if (t.name.isBlank() || t.name.startsWith("Track ", ignoreCase = true)) {
                    ifoLabel
                } else {
                    "$ifoLabel • ${t.name}"
                }
                VlcTrackOption(t.id, label)
            } else {
                VlcTrackOption(t.id, t.name)
            }
        }.orEmpty()
        audioTracks = aTracks
        currentAudioTrackId = mediaPlayer.audioTrack

        val sTracks = mediaPlayer.spuTracks?.map { VlcTrackOption(it.id, it.name) }.orEmpty()
        subtitleTracks = sTracks

        val keepMenuSpu = currentEpisode.isIso && !currentEpisode.isPgcVirtualStream
        if (!userToggledSubtitles && !keepMenuSpu) {
            if (mediaPlayer.spuTrack != -1) {
                mediaPlayer.spuTrack = -1
            }
            currentSubtitleTrackId = -1
        } else {
            currentSubtitleTrackId = mediaPlayer.spuTrack
        }
    }

    fun refreshDiscStructure(titleOverride: Int? = null) {
        if (!currentEpisode.isIso || currentEpisode.isPgcVirtualStream || activeEngine != DriveVideoEngine.VLC) return
        val titles = runCatching { mediaPlayer.titles }.getOrNull()
        dvdTitles = titles?.mapIndexed { idx, t ->
            val label = t.name?.takeIf { it.isNotBlank() }
                ?: if (t.isMenu) "Menu $idx" else String.format(Locale.US, "Title %02d", idx)
            VlcTitleOption(index = idx, name = label, durationMs = t.duration, isMenu = t.isMenu)
        }.orEmpty()
        val activeTitle = runCatching { mediaPlayer.title }.getOrDefault(-1)
        currentTitleIndex = activeTitle
        currentChapterIndex = runCatching { mediaPlayer.chapter }.getOrDefault(-1)
        val inspectTitle = titleOverride ?: selectedDrawerTitleIndex.takeIf { it in dvdTitles.indices } ?: activeTitle
        dvdChapters = if (inspectTitle >= 0) {
            runCatching { mediaPlayer.getChapters(inspectTitle) }.getOrNull()?.mapIndexed { idx, c ->
                val label = c.name?.takeIf { it.isNotBlank() }
                    ?: String.format(Locale.US, "Chapter %02d", idx + 1)
                VlcChapterOption(index = idx, name = label, timeOffsetMs = c.timeOffset, durationMs = c.duration)
            }.orEmpty()
        } else {
            emptyList()
        }
    }

    fun sendDvdNav(action: Int, label: String? = null) {
        runCatching { mediaPlayer.navigate(action) }
        if (label != null) {
            skipFeedback = label
            skipFeedbackTick += 1
        }
        hudInteractionTick += 1
    }

    fun navigateToRootMenu() {
        // libvlc_navigate_popup = 5 jumps out of First-Play episode submenus on Fox DVDs; fallback to menu title.
        val menuIdx = dvdTitles.firstOrNull { it.isMenu }?.index ?: 0
        val popupOk = runCatching { mediaPlayer.navigate(5) }.isSuccess
        if (!popupOk) {
            runCatching { mediaPlayer.title = menuIdx }
        }
        isDvdMenuMode = true
        showHud = false
        showDvdRemotePad = false
        showDiscTitlesDrawer = false
        showDvdModeBanner = true
        dvdBannerTick += 1
        skipFeedback = "Disc Home Menu"
        skipFeedbackTick += 1
        refreshDiscStructure()
    }

    fun toggleClosedCaptions() {
        userToggledSubtitles = true
        hudInteractionTick += 1
        val exo = activeExoPlayer
        if (exo != null) {
            val nextEnabled = !exoCaptionsEnabled
            exoCaptionsEnabled = nextEnabled
            exo.trackSelectionParameters = exo.trackSelectionParameters.buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, !nextEnabled)
                .build()
            return
        }
        if (currentSubtitleTrackId != -1) {
            preferredSubtitleTrackId = currentSubtitleTrackId
            mediaPlayer.spuTrack = -1
            currentSubtitleTrackId = -1
        } else {
            val target = selectableSubtitles.firstOrNull { it.id == preferredSubtitleTrackId }
                ?: selectableSubtitles.firstOrNull()
            if (target != null) {
                preferredSubtitleTrackId = target.id
                mediaPlayer.spuTrack = target.id
                currentSubtitleTrackId = target.id
            }
        }
    }

    fun startEpisode(
        episode: PlayerEpisode,
        engineOverride: DriveVideoEngine = activeEngine,
        overrideResumeSec: Double? = null
    ) {
        val samePhysicalIso = currentEpisode.isPgcVirtualStream && episode.isPgcVirtualStream &&
            currentEpisode.id.substringBefore('#') == episode.id.substringBefore('#')
        if (episode.id != currentEpisode.id) {
            saveProgress(force = true)
            if (!samePhysicalIso) {
                proxy.clearCache()
            }
        }
        proxy.abortActiveStreams()
        releaseActiveExoPlayer()

        val isNativeMenu = episode.isIso && !episode.isPgcVirtualStream
        val effectiveEngine = if (episode.isIso) DriveVideoEngine.VLC else engineOverride
        activeEngine = effectiveEngine
        currentEpisode = episode
        pendingResumeSec = overrideResumeSec?.takeIf { it > 1.0 }
        isLoading = true
        isPlaying = false
        currentTimeSec = overrideResumeSec?.coerceAtLeast(0.0) ?: 0.0
        vlcLengthMs = 0L
        durationSec = episode.knownDurationSec ?: 0.0
        audioTracks = emptyList()
        subtitleTracks = emptyList()
        currentAudioTrackId = -1
        currentSubtitleTrackId = -1
        preferredSubtitleTrackId = -1
        userToggledSubtitles = false
        didDisableInitialSubtitles = false
        didAttemptResume = false
        seekIgnoreUntilMs = 0L
        errorMessage = null
        isDvdMenuMode = isNativeMenu
        showDvdRemotePad = false
        showDiscTitlesDrawer = false
        dvdTitles = emptyList()
        dvdChapters = emptyList()
        currentTitleIndex = -1
        currentChapterIndex = -1
        selectedDrawerTitleIndex = -1
        if (isNativeMenu) {
            showHud = false
            showDvdModeBanner = true
            dvdBannerTick += 1
        }
        val directUrl = episode.streamUrl?.trim()?.takeIf { it.isNotEmpty() }
        statusMessage = when {
            episode.isPgcVirtualStream -> "Opening episode via block cache…"
            directUrl != null -> "Connecting to live stream…"
            isNativeMenu -> "Opening DVD Menu via libdvdnav…"
            else -> "Connecting to Drive proxy…"
        }

        if (!proxy.ensureStarted()) {
            isLoading = false
            errorMessage = proxy.lastProxyStatus.value
            return
        }

        val resolvedUrl = when {
            episode.isPgcVirtualStream && directUrl != null -> directUrl
            directUrl != null -> {
                val sid = proxy.registerHlsSession(
                    referer = episode.referer,
                    origin = episode.origin,
                    userAgent = episode.userAgent
                )
                proxy.hlsStreamUrl(directUrl, sid)
            }
            else -> proxy.streamUrl(episode.id, isIso = episode.isIso)
        }

        if (effectiveEngine == DriveVideoEngine.EXOPLAYER) {
            vlcExecutor.execute { runCatching { mediaPlayer.stop() } }
            val renderersFactory = DefaultRenderersFactory(context)
                .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_PREFER)
                .setEnableDecoderFallback(true)
            val dataSourceFactory = OkHttpDataSource.Factory(exoOkHttpClient)
            val player = ExoPlayer.Builder(context, renderersFactory)
                .setMediaSourceFactory(DefaultMediaSourceFactory(dataSourceFactory))
                .build()
            exoCaptionsEnabled = false
            player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
                .build()
            player.addListener(object : Player.Listener {
                override fun onPlaybackStateChanged(playbackState: Int) {
                    if (isPlayerDisposed || activeExoPlayer !== player) return
                    when (playbackState) {
                        Player.STATE_BUFFERING -> {
                            isLoading = true
                            statusMessage = "Buffering ExoPlayer…"
                        }
                        Player.STATE_READY -> {
                            isLoading = false
                            errorMessage = null
                            val durMs = player.duration
                            if (durMs != C.TIME_UNSET && durMs > 0L) {
                                durationSec = durMs / 1000.0
                            }
                            if (!didAttemptResume) {
                                didAttemptResume = true
                                val manualSec = pendingResumeSec
                                pendingResumeSec = null
                                if (manualSec != null && manualSec > 1.0) {
                                    player.seekTo((manualSec * 1000.0).toLong())
                                } else if (!currentEpisode.isLiveStream && durationSec > 0.0) {
                                    val saved = playbackStore.progress(currentEpisode.id)
                                    if (saved != null && saved.position > 1.0 && saved.position / durationSec < 0.95) {
                                        player.seekTo((saved.position * 1000.0).toLong())
                                    }
                                }
                            }
                            isPlaying = player.isPlaying
                        }
                        Player.STATE_ENDED -> {
                            isPlaying = false
                            persistAndSyncProgress()
                            if (hasNext) {
                                startEpisode(queue[currentIndex + 1], engineOverride = DriveVideoEngine.EXOPLAYER)
                            }
                        }
                    }
                }

                override fun onIsPlayingChanged(playing: Boolean) {
                    if (isPlayerDisposed || activeExoPlayer !== player) return
                    isPlaying = playing
                    if (playing) {
                        isLoading = false
                        errorMessage = null
                    }
                }

                override fun onPlayerError(error: PlaybackException) {
                    if (isPlayerDisposed || activeExoPlayer !== player) return
                    isLoading = false
                    isPlaying = false
                    errorMessage = "ExoPlayer error (${error.errorCodeName}). Try switching Engine to VLC."
                }
            })
            activeExoPlayer = player
            player.setMediaItem(MediaItem.fromUri(resolvedUrl))
            player.playWhenReady = true
            player.prepare()
            return
        }

        val streamUri = Uri.parse(resolvedUrl)
        val media = Media(libVlc, streamUri).apply {
            addOption(":network-caching=${if (episode.isIso) 1500 else 1000}")
            addOption(":file-caching=1000")
            addOption(":clock-jitter=0")
            addOption(":no-sub-autodetect-file")
            if (isNativeMenu) {
                addOption(":dvdnav-menu")
            }
        }
        vlcExecutor.execute {
            if (isPlayerDisposed) {
                runCatching { media.release() }
                return@execute
            }
            runCatching { mediaPlayer.stop() }
            if (isPlayerDisposed) {
                runCatching { media.release() }
                return@execute
            }
            mediaPlayer.media = media
            media.release()
            // Keep SPU enabled only for native DVD menus so menu highlight cursors stay visible.
            if (!isNativeMenu) {
                mediaPlayer.spuTrack = -1
            }
            mediaPlayer.play()
        }
    }

    fun toggleEngine() {
        val resumeSec = currentTimeSec
        val nextEngine = if (activeEngine == DriveVideoEngine.VLC) {
            DriveVideoEngine.EXOPLAYER
        } else {
            DriveVideoEngine.VLC
        }
        skipFeedback = "Engine: ${nextEngine.label}"
        skipFeedbackTick += 1
        hudInteractionTick += 1
        startEpisode(currentEpisode, engineOverride = nextEngine, overrideResumeSec = resumeSec)
    }

    // Keep TV screen awake during playback
    DisposableEffect(Unit) {
        val window = context.findActivity()?.window
        window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        onDispose {
            window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    // Register event listener once and release LibVLC cleanly on dispose.
    DisposableEffect(mediaPlayer) {
        isPlayerDisposed = false
        mediaPlayer.setEventListener { event ->
            mainHandler.post {
                if (isPlayerDisposed || activeEngine != DriveVideoEngine.VLC) return@post
                when (event.type) {
                    MediaPlayer.Event.Opening -> {
                        statusMessage = "Opening stream…"
                    }

                    MediaPlayer.Event.Buffering -> {
                        statusMessage = "Buffering ${event.buffering.toInt()}%…"
                        if (event.buffering >= 100f) {
                            isLoading = false
                        }
                    }

                    MediaPlayer.Event.Playing -> {
                        isPlaying = true
                        isLoading = false
                        errorMessage = null
                        runCatching {
                            mediaPlayer.setAudioDelay(driveSettings.audioDelayMs.value * 1000L)
                        }
                        val keepMenuSpu = currentEpisode.isIso && !currentEpisode.isPgcVirtualStream
                        if (!didDisableInitialSubtitles && !userToggledSubtitles && !keepMenuSpu) {
                            didDisableInitialSubtitles = true
                            mediaPlayer.spuTrack = -1
                            currentSubtitleTrackId = -1
                        }
                        refreshTracks()
                        refreshDiscStructure()
                    }

                    MediaPlayer.Event.Paused -> {
                        isPlaying = false
                        persistAndSyncProgress()
                    }

                    MediaPlayer.Event.Vout, MediaPlayer.Event.ESAdded -> {
                        val keepMenuSpu = currentEpisode.isIso && !currentEpisode.isPgcVirtualStream
                        if (!didDisableInitialSubtitles && !userToggledSubtitles && !keepMenuSpu && mediaPlayer.spuTrack != -1) {
                            didDisableInitialSubtitles = true
                            mediaPlayer.spuTrack = -1
                            currentSubtitleTrackId = -1
                        }
                        refreshTracks()
                        refreshDiscStructure()
                    }

                    MediaPlayer.Event.LengthChanged -> {
                        if (event.lengthChanged > 0) {
                            vlcLengthMs = event.lengthChanged
                            val vlcSec = event.lengthChanged / 1000.0
                            val known = currentEpisode.knownDurationSec
                            durationSec = if (known != null && known > 0.0 &&
                                currentEpisode.isPgcVirtualStream &&
                                kotlin.math.abs(vlcSec - known) > known * 0.12
                            ) {
                                known
                            } else {
                                vlcSec
                            }
                        }
                        refreshDiscStructure()
                    }

                    MediaPlayer.Event.TimeChanged -> {
                        if (event.timeChanged > 0L || mediaPlayer.time > 0L) {
                            isLoading = false
                        }
                        isPlaying = mediaPlayer.isPlaying
                        if (System.currentTimeMillis() >= seekIgnoreUntilMs) {
                            currentTimeSec = (event.timeChanged.coerceAtLeast(0L)) / 1000.0
                        }
                        val len = mediaPlayer.length
                        if (len > 0L) {
                            vlcLengthMs = len
                            val vlcSec = len / 1000.0
                            val known = currentEpisode.knownDurationSec
                            durationSec = if (known != null && known > 0.0 &&
                                currentEpisode.isPgcVirtualStream &&
                                kotlin.math.abs(vlcSec - known) > known * 0.12
                            ) {
                                known
                            } else {
                                vlcSec
                            }
                        }
                        val keepMenuSpu = currentEpisode.isIso && !currentEpisode.isPgcVirtualStream
                        if (!didAttemptResume && durationSec > 0.0) {
                            didAttemptResume = true
                            val manualSec = pendingResumeSec
                            pendingResumeSec = null
                            if (manualSec != null && manualSec > 1.0) {
                                seekTo(manualSec)
                            } else if (!currentEpisode.isLiveStream && !keepMenuSpu) {
                                val saved = playbackStore.progress(currentEpisode.id)
                                if (saved != null && saved.position > 1.0 && saved.position / durationSec < 0.95) {
                                    seekTo(saved.position)
                                }
                            }
                        }
                        if (!didDisableInitialSubtitles && !userToggledSubtitles && !keepMenuSpu) {
                            didDisableInitialSubtitles = true
                            mediaPlayer.spuTrack = -1
                            currentSubtitleTrackId = -1
                        }
                        if (keepMenuSpu && dvdTitles.isEmpty()) {
                            refreshDiscStructure()
                        }
                        saveProgress(force = false)
                    }

                    MediaPlayer.Event.EndReached -> {
                        isPlaying = false
                        persistAndSyncProgress()
                        if (hasNext) {
                            startEpisode(queue[currentIndex + 1])
                        }
                    }

                    MediaPlayer.Event.EncounteredError -> {
                        isLoading = false
                        isPlaying = false
                        errorMessage = "Playback failed (${proxy.lastProxyStatus.value})."
                    }
                }
            }
        }

        onDispose {
            isPlayerDisposed = true
            persistAndSyncProgress()
            releaseActiveExoPlayer()
            mediaPlayer.setEventListener(null)
            // Abort proxy sockets first so LibVLC input_Close returns quickly, and run stop/release off main thread.
            proxy.abortActiveStreams()
            if (currentEpisode.clearProxyOnClose) {
                proxy.clearCache()
            }
            runCatching { mediaPlayer.detachViews() }
            vlcExecutor.execute {
                runCatching { mediaPlayer.stop() }
                runCatching { mediaPlayer.release() }
                runCatching { libVlc.release() }
            }
            vlcExecutor.shutdown()
        }
    }

    LaunchedEffect(activeExoPlayer) {
        val exo = activeExoPlayer ?: return@LaunchedEffect
        while (!isPlayerDisposed && activeExoPlayer === exo) {
            if (System.currentTimeMillis() >= seekIgnoreUntilMs) {
                currentTimeSec = (exo.currentPosition.coerceAtLeast(0L)) / 1000.0
            }
            val durMs = exo.duration
            if (durMs != C.TIME_UNSET && durMs > 0L) {
                durationSec = durMs / 1000.0
            }
            isPlaying = exo.isPlaying
            saveProgress(force = false)
            delay(400L)
        }
    }

    // Auto-hide HUD after 5 seconds during active playback
    LaunchedEffect(
        showHud,
        isPlaying,
        isScrubbing,
        hudInteractionTick,
        showEpisodeDrawer,
        showDiscTitlesDrawer,
        showDvdRemotePad,
        showAudioDialog,
        showSubtitleDialog
    ) {
        if (showHud && isPlaying && !isScrubbing && !showEpisodeDrawer && !showDiscTitlesDrawer &&
            !showDvdRemotePad && !showAudioDialog && !showSubtitleDialog
        ) {
            delay(5_000L)
            showHud = false
        }
    }

    // Auto-fade DVD Menu Mode pill badge after 4 seconds
    LaunchedEffect(dvdBannerTick) {
        if (dvdBannerTick > 0) {
            showDvdModeBanner = true
            delay(4_000L)
            showDvdModeBanner = false
        }
    }

    // Manage focus smoothly between player root and HUD play/pause button
    LaunchedEffect(showHud, showEpisodeDrawer, showDiscTitlesDrawer, showAudioDialog, showSubtitleDialog) {
        if (!showEpisodeDrawer && !showDiscTitlesDrawer && !showAudioDialog && !showSubtitleDialog) {
            delay(40L)
            if (showHud) {
                runCatching { playPauseFocusRequester.requestFocus() }
            } else {
                runCatching { playerRootFocusRequester.requestFocus() }
            }
        }
    }

    // Clear skip feedback badge
    LaunchedEffect(skipFeedbackTick) {
        if (skipFeedbackTick > 0) {
            delay(1_100L)
            skipFeedback = null
        }
    }

    val isNativeMenuIso = currentEpisode.isIso && !currentEpisode.isPgcVirtualStream

    BackHandler(enabled = true) {
        when {
            showAudioDialog -> showAudioDialog = false
            showSubtitleDialog -> showSubtitleDialog = false
            showDiscTitlesDrawer -> showDiscTitlesDrawer = false
            showEpisodeDrawer -> showEpisodeDrawer = false
            isNativeMenuIso && !showHud -> {
                showHud = true
                hudInteractionTick += 1
            }
            isNativeMenuIso && showHud -> {
                saveProgress(force = true)
                onClose()
            }
            showHud -> showHud = false
            else -> {
                saveProgress(force = true)
                onClose()
            }
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .focusRequester(playerRootFocusRequester)
            .focusable()
            .onPreviewKeyEvent { keyEvent ->
                if (keyEvent.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                if (showEpisodeDrawer || showDiscTitlesDrawer || showAudioDialog || showSubtitleDialog) {
                    return@onPreviewKeyEvent false
                }

                val code = keyEvent.nativeKeyEvent.keyCode

                if (isNativeMenuIso && code == KeyEvent.KEYCODE_MENU) {
                    navigateToRootMenu()
                    return@onPreviewKeyEvent true
                }

                // Dual-mode remote routing for native DVD menu ISOs: send D-pad directly to libdvdnav when HUD is hidden
                if (isNativeMenuIso && isDvdMenuMode && !showHud) {
                    when (code) {
                        KeyEvent.KEYCODE_DPAD_UP -> {
                            sendDvdNav(MediaPlayer.Navigate.Up)
                            return@onPreviewKeyEvent true
                        }
                        KeyEvent.KEYCODE_DPAD_DOWN -> {
                            sendDvdNav(MediaPlayer.Navigate.Down)
                            return@onPreviewKeyEvent true
                        }
                        KeyEvent.KEYCODE_DPAD_LEFT -> {
                            sendDvdNav(MediaPlayer.Navigate.Left)
                            return@onPreviewKeyEvent true
                        }
                        KeyEvent.KEYCODE_DPAD_RIGHT -> {
                            sendDvdNav(MediaPlayer.Navigate.Right)
                            return@onPreviewKeyEvent true
                        }
                        KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                            sendDvdNav(MediaPlayer.Navigate.Activate)
                            return@onPreviewKeyEvent true
                        }
                    }
                }

                when (code) {
                    KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, KeyEvent.KEYCODE_SPACE -> {
                        togglePlayPause()
                        showHud = true
                        true
                    }

                    KeyEvent.KEYCODE_MEDIA_REWIND -> {
                        skipBy(-10.0)
                        true
                    }

                    KeyEvent.KEYCODE_MEDIA_FAST_FORWARD -> {
                        skipBy(10.0)
                        true
                    }

                    KeyEvent.KEYCODE_DPAD_LEFT -> {
                        if (!showHud) {
                            skipBy(-10.0)
                            true
                        } else {
                            hudInteractionTick += 1
                            false
                        }
                    }

                    KeyEvent.KEYCODE_DPAD_RIGHT -> {
                        if (!showHud) {
                            skipBy(10.0)
                            true
                        } else {
                            hudInteractionTick += 1
                            false
                        }
                    }

                    KeyEvent.KEYCODE_DPAD_CENTER,
                    KeyEvent.KEYCODE_ENTER,
                    KeyEvent.KEYCODE_DPAD_UP,
                    KeyEvent.KEYCODE_DPAD_DOWN -> {
                        if (!showHud) {
                            showHud = true
                            hudInteractionTick += 1
                            true
                        } else {
                            hudInteractionTick += 1
                            false
                        }
                    }

                    else -> false
                }
            }
    ) {
        if (activeEngine == DriveVideoEngine.EXOPLAYER) {
            AndroidView(
                factory = { viewCtx ->
                    PlayerView(viewCtx).apply {
                        useController = false
                        keepScreenOn = true
                        player = activeExoPlayer
                    }
                },
                update = { view ->
                    view.player = activeExoPlayer
                },
                modifier = Modifier.fillMaxSize()
            )
        } else {
            AndroidView(
                factory = { viewCtx ->
                    VLCVideoLayout(viewCtx).also { layout ->
                        mediaPlayer.attachViews(layout, null, false, false)
                        if (!didStartInitialPlayback) {
                            didStartInitialPlayback = true
                            layout.post {
                                if (!isPlayerDisposed) {
                                    startEpisode(initialEpisode)
                                }
                            }
                        }
                    }
                },
                update = {},
                modifier = Modifier.fillMaxSize()
            )
        }

        // Transparent tap layer (does not steal D-pad focus) so touchscreens/mice can toggle Player HUD
        Box(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(currentEpisode.isIso) {
                    detectTapGestures {
                        showHud = !showHud
                        hudInteractionTick += 1
                    }
                }
        )

        AnimatedVisibility(
            visible = isNativeMenuIso && showDvdModeBanner && !showHud,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier
                .align(Alignment.TopCenter)
                .padding(top = 24.dp)
        ) {
            Box(
                modifier = Modifier
                    .clip(RoundedCornerShape(20.dp))
                    .background(Color.Black.copy(alpha = 0.72f))
                    .border(1.dp, Color(0xFFD97706).copy(alpha = 0.7f), RoundedCornerShape(20.dp))
                    .padding(horizontal = 16.dp, vertical = 8.dp)
            ) {
                Text(
                    text = if (isDvdMenuMode) {
                        "DVD Menu Mode • Press BACK for Player HUD"
                    } else {
                        "Seek / Controls Mode • Press MENU for DVD Menu"
                    },
                    color = Color.White,
                    fontSize = 13.sp,
                    fontWeight = FontWeight.SemiBold
                )
            }
        }

        if (isLoading && errorMessage == null) {
            Column(
                modifier = Modifier
                    .align(Alignment.Center)
                    .background(Color(0xAA0A0A0F), RoundedCornerShape(14.dp))
                    .padding(horizontal = 24.dp, vertical = 18.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                CircularProgressIndicator(color = Color(0xFF3B82F6))
                Text(statusMessage, color = Color.White.copy(alpha = 0.9f), fontSize = 14.sp)
                Text(proxyStatus, color = Color(0xFF9CA3AF), fontSize = 12.sp)
            }
        }

        if (errorMessage != null) {
            Column(
                modifier = Modifier
                    .align(Alignment.Center)
                    .background(Color(0xCC141621), RoundedCornerShape(16.dp))
                    .padding(24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Text(errorMessage.orEmpty(), color = Color(0xFFFCA5A5), fontSize = 15.sp)
                PlayerPillButton(label = "Retry", isPrimary = true) {
                    startEpisode(currentEpisode)
                }
            }
        }

        skipFeedback?.let { label ->
            Box(
                modifier = Modifier
                    .align(Alignment.Center)
                    .background(Color.Black.copy(alpha = 0.72f), RoundedCornerShape(24.dp))
                    .padding(horizontal = 24.dp, vertical = 12.dp)
            ) {
                Text(label, color = Color.White, fontSize = 24.sp, fontWeight = FontWeight.Bold)
            }
        }

        // Player HUD Overlay
        AnimatedVisibility(
            visible = showHud,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier.fillMaxSize()
        ) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(
                        Brush.verticalGradient(
                            colors = listOf(
                                Color.Black.copy(alpha = 0.78f),
                                Color.Transparent,
                                Color.Transparent,
                                Color.Black.copy(alpha = 0.88f)
                            )
                        )
                    )
                    .padding(horizontal = 32.dp, vertical = 24.dp)
            ) {
                // Top Bar
                Row(
                    modifier = Modifier
                        .align(Alignment.TopStart)
                        .fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    PlayerIconButton(
                        icon = Icons.Default.Close,
                        contentDescription = "Close Player",
                        onClick = {
                            saveProgress(force = true)
                            onClose()
                        }
                    )
                    Spacer(Modifier.width(16.dp))
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = currentEpisode.title,
                            color = Color.White,
                            fontSize = 20.sp,
                            fontWeight = FontWeight.Bold,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        currentEpisode.subtitle?.let { sub ->
                            Text(
                                text = sub,
                                color = Color.White.copy(alpha = 0.7f),
                                fontSize = 13.sp
                            )
                        }
                    }

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        if (isNativeMenuIso) {
                            PlayerPillButton(
                                label = "Disc Home Menu",
                                icon = Icons.Default.Home
                            ) {
                                navigateToRootMenu()
                            }

                            PlayerPillButton(
                                label = if (isDvdMenuMode) "DVD Menu D-Pad" else "Seek / Controls",
                                icon = Icons.Default.Gamepad,
                                isPrimary = isDvdMenuMode
                            ) {
                                if (isDvdMenuMode) {
                                    isDvdMenuMode = false
                                    showDvdModeBanner = true
                                    dvdBannerTick += 1
                                    hudInteractionTick += 1
                                } else {
                                    isDvdMenuMode = true
                                    showDvdRemotePad = false
                                    showHud = false
                                    showDvdModeBanner = true
                                    dvdBannerTick += 1
                                }
                            }

                            PlayerPillButton(
                                label = "Remote",
                                icon = Icons.Default.KeyboardArrowUp,
                                isPrimary = showDvdRemotePad
                            ) {
                                showDvdRemotePad = !showDvdRemotePad
                                hudInteractionTick += 1
                            }

                            PlayerPillButton(
                                label = if (dvdTitles.isNotEmpty()) "Disc Titles (${dvdTitles.size})" else "Disc Titles",
                                icon = Icons.Default.Album
                            ) {
                                refreshDiscStructure()
                                selectedDrawerTitleIndex = currentTitleIndex
                                showDiscTitlesDrawer = true
                            }
                        }

                        if (activeEngine == DriveVideoEngine.VLC) {
                            AudioSyncControl(
                                delayMs = audioDelayMs,
                                onDecrease = { adjustAudioDelay(-50L) },
                                onReset = { adjustAudioDelay(DriveSettings.DEFAULT_AUDIO_DELAY_MS - audioDelayMs) },
                                onIncrease = { adjustAudioDelay(50L) }
                            )
                        }

                        if (!currentEpisode.isIso) {
                            PlayerPillButton(
                                label = "Engine: ${activeEngine.label}",
                                icon = Icons.Default.SwapHoriz,
                                isPrimary = activeEngine == DriveVideoEngine.EXOPLAYER
                            ) {
                                toggleEngine()
                            }
                        }

                        if (queue.size > 1 || currentEpisode.dvdChapters.size > 1) {
                            PlayerPillButton(
                                label = if (currentEpisode.isPgcVirtualStream) "Disc / Episodes" else "Episodes (${queue.size})",
                                icon = if (currentEpisode.isPgcVirtualStream) Icons.Default.Album else Icons.Default.List
                            ) {
                                showEpisodeDrawer = true
                            }
                        }
                    }
                }

                // Optional translucent On-Screen DVD Remote Pad for touch / mouse / remote fallback
                if (isNativeMenuIso && showDvdRemotePad) {
                    DvdRemotePadOverlay(
                        modifier = Modifier
                            .align(Alignment.CenterEnd)
                            .padding(end = 12.dp),
                        onUp = { sendDvdNav(MediaPlayer.Navigate.Up) },
                        onDown = { sendDvdNav(MediaPlayer.Navigate.Down) },
                        onLeft = { sendDvdNav(MediaPlayer.Navigate.Left) },
                        onRight = { sendDvdNav(MediaPlayer.Navigate.Right) },
                        onOk = { sendDvdNav(MediaPlayer.Navigate.Activate) },
                        onMenu = { navigateToRootMenu() }
                    )
                }

                // Bottom Bar (Progress + D-Pad Controls)
                Column(
                    modifier = Modifier
                        .align(Alignment.BottomStart)
                        .fillMaxWidth(),
                    verticalArrangement = Arrangement.spacedBy(14.dp)
                ) {
                    val maxDuration = maxOf(durationSec, 1.0).toFloat()
                    val sliderDisplaySec = if (isScrubbing) scrubPositionSec else currentTimeSec
                    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Slider(
                            value = sliderDisplaySec.toFloat().coerceIn(0f, maxDuration),
                            onValueChange = { newVal ->
                                isScrubbing = true
                                scrubPositionSec = newVal.toDouble()
                                hudInteractionTick += 1
                            },
                            onValueChangeFinished = {
                                val target = scrubPositionSec
                                isScrubbing = false
                                seekTo(target)
                                hudInteractionTick += 1
                            },
                            valueRange = 0f..maxDuration,
                            colors = SliderDefaults.colors(
                                thumbColor = Color(0xFF60A5FA),
                                activeTrackColor = Color(0xFF3B82F6),
                                inactiveTrackColor = Color.White.copy(alpha = 0.25f)
                            ),
                            modifier = Modifier
                                .fillMaxWidth()
                                .focusProperties { canFocus = false }
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            Text(formatDuration(sliderDisplaySec), color = Color.White, fontSize = 13.sp)
                            Text(
                                text = when {
                                    durationSec > 0.0 -> formatDuration(durationSec)
                                    currentEpisode.isLiveStream -> "LIVE"
                                    else -> "--:--"
                                },
                                color = Color.White.copy(alpha = 0.75f),
                                fontSize = 13.sp
                            )
                        }
                    }

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.Center
                    ) {
                        if (queue.size > 1) {
                            PlayerIconButton(
                                icon = Icons.Default.SkipPrevious,
                                contentDescription = "Previous Episode",
                                enabled = hasPrev,
                                onClick = {
                                    if (hasPrev) startEpisode(queue[currentIndex - 1])
                                }
                            )
                            Spacer(Modifier.width(12.dp))
                        }

                        PlayerIconButton(
                            icon = Icons.Default.Replay10,
                            contentDescription = "Rewind 10 seconds",
                            onClick = { skipBy(-10.0) }
                        )
                        Spacer(Modifier.width(16.dp))

                        PlayerIconButton(
                            icon = if (isPlaying) Icons.Default.Pause else Icons.Default.PlayArrow,
                            contentDescription = if (isPlaying) "Pause" else "Play",
                            modifier = Modifier.focusRequester(playPauseFocusRequester),
                            isPrimary = true,
                            sizeDp = 60,
                            onClick = { togglePlayPause() }
                        )

                        Spacer(Modifier.width(16.dp))
                        PlayerIconButton(
                            icon = Icons.Default.Forward10,
                            contentDescription = "Forward 10 seconds",
                            onClick = { skipBy(10.0) }
                        )

                        if (queue.size > 1) {
                            Spacer(Modifier.width(12.dp))
                            PlayerIconButton(
                                icon = Icons.Default.SkipNext,
                                contentDescription = "Next Episode",
                                enabled = hasNext,
                                onClick = {
                                    if (hasNext) startEpisode(queue[currentIndex + 1])
                                }
                            )
                        }

                        Spacer(Modifier.width(24.dp))

                        val captionsActive = if (activeExoPlayer != null) {
                            exoCaptionsEnabled
                        } else {
                            currentSubtitleTrackId != -1
                        }
                        PlayerPillButton(
                            label = if (captionsActive) "CC ON" else "CC OFF",
                            icon = Icons.Default.ClosedCaption,
                            isPrimary = captionsActive,
                            enabled = activeExoPlayer != null || selectableSubtitles.isNotEmpty()
                        ) {
                            toggleClosedCaptions()
                        }

                        if (selectableSubtitles.size > 1) {
                            Spacer(Modifier.width(10.dp))
                            PlayerPillButton(
                                label = "Subtitles",
                                icon = Icons.Default.Subtitles
                            ) {
                                showSubtitleDialog = true
                            }
                        }

                        if (audioTracks.size > 1) {
                            Spacer(Modifier.width(10.dp))
                            PlayerPillButton(
                                label = "Audio",
                                icon = Icons.Default.Audiotrack
                            ) {
                                showAudioDialog = true
                            }
                        }
                    }
                }
            }
        }

        // Disc Titles & Chapters Drawer (DVD ISO)
        if (showDiscTitlesDrawer) {
            TrackOrEpisodeModal(
                title = "Disc Titles",
                onDismiss = { showDiscTitlesDrawer = false }
            ) {
                if (dvdTitles.isEmpty()) {
                    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Text(
                            text = "No DVD titles reported yet. Use the DVD Menu or wait for disc playback to initialize.",
                            color = Color(0xFF9CA3AF),
                            fontSize = 14.sp
                        )
                    }
                } else {
                    LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        item(key = "root-menu-btn") {
                            ModalOptionRow(
                                title = "Root DVD Menu",
                                subtitle = "Return to interactive disc menu",
                                selected = false,
                                onClick = { navigateToRootMenu() }
                            )
                        }
                        items(dvdTitles, key = { "title-${it.index}" }) { titleOpt ->
                            val isActive = titleOpt.index == currentTitleIndex
                            val sub = buildString {
                                if (titleOpt.isMenu) append("Menu")
                                if (titleOpt.durationMs > 0L) {
                                    if (isNotEmpty()) append(" • ")
                                    append(formatDuration(titleOpt.durationMs / 1000.0))
                                }
                            }.ifEmpty { null }
                            ModalOptionRow(
                                title = titleOpt.name,
                                subtitle = sub,
                                selected = isActive,
                                onClick = {
                                    runCatching { mediaPlayer.title = titleOpt.index }
                                    currentTitleIndex = titleOpt.index
                                    selectedDrawerTitleIndex = titleOpt.index
                                    isDvdMenuMode = titleOpt.isMenu
                                    showDiscTitlesDrawer = false
                                    showHud = false
                                    showDvdModeBanner = true
                                    dvdBannerTick += 1
                                    refreshDiscStructure(titleOverride = titleOpt.index)
                                }
                            )
                        }
                        if (dvdChapters.size > 1) {
                            item(key = "chapters-header") {
                                Text(
                                    text = "Chapters (Title ${if (selectedDrawerTitleIndex >= 0) selectedDrawerTitleIndex else currentTitleIndex})",
                                    color = Color(0xFF93C5FD),
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.Bold,
                                    modifier = Modifier.padding(top = 8.dp, bottom = 2.dp)
                                )
                            }
                            items(dvdChapters, key = { "chapter-${it.index}" }) { chapter ->
                                val sub = if (chapter.timeOffsetMs >= 0L) {
                                    formatDuration(chapter.timeOffsetMs / 1000.0)
                                } else null
                                ModalOptionRow(
                                    title = chapter.name,
                                    subtitle = sub,
                                    selected = chapter.index == currentChapterIndex,
                                    onClick = {
                                        if (selectedDrawerTitleIndex >= 0 && selectedDrawerTitleIndex != currentTitleIndex) {
                                            runCatching { mediaPlayer.title = selectedDrawerTitleIndex }
                                            currentTitleIndex = selectedDrawerTitleIndex
                                        }
                                        runCatching { mediaPlayer.chapter = chapter.index }
                                        currentChapterIndex = chapter.index
                                        isDvdMenuMode = false
                                        showDiscTitlesDrawer = false
                                        showHud = false
                                    }
                                )
                            }
                        }
                    }
                }
            }
        }

        // Episode Switcher Overlay
        if (showEpisodeDrawer) {
            TrackOrEpisodeModal(
                title = if (currentEpisode.isPgcVirtualStream) "Disc / Episodes" else "Episodes",
                onDismiss = { showEpisodeDrawer = false }
            ) {
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (currentEpisode.dvdChapters.size > 1) {
                        item(key = "pgc-chapters-hdr") {
                            Text(
                                text = "Chapters",
                                color = Color(0xFFFBBF24),
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Bold
                            )
                        }
                        items(currentEpisode.dvdChapters, key = { "pgc-ch-${it.index}" }) { chap ->
                            ModalOptionRow(
                                title = chap.displayName,
                                subtitle = formatDuration(chap.startSeconds),
                                selected = false,
                                onClick = {
                                    showEpisodeDrawer = false
                                    seekTo(chap.startSeconds)
                                }
                            )
                        }
                        item(key = "pgc-disc-hdr") {
                            Text(
                                text = "On This Disc",
                                color = Color(0xFF93C5FD),
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Bold,
                                modifier = Modifier.padding(top = 8.dp)
                            )
                        }
                    }
                    items(queue, key = { it.id }) { ep ->
                        val active = ep.id == currentEpisode.id
                        ModalOptionRow(
                            title = ep.shortTitle,
                            subtitle = ep.subtitle,
                            selected = active,
                            onClick = {
                                showEpisodeDrawer = false
                                if (!active) startEpisode(ep)
                            }
                        )
                    }
                }
            }
        }

        // Audio Track Picker
        if (showAudioDialog) {
            TrackOrEpisodeModal(
                title = "Audio Tracks",
                onDismiss = { showAudioDialog = false }
            ) {
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(audioTracks, key = { it.id }) { track ->
                        ModalOptionRow(
                            title = track.name,
                            subtitle = null,
                            selected = track.id == currentAudioTrackId,
                            onClick = {
                                mediaPlayer.audioTrack = track.id
                                currentAudioTrackId = track.id
                                showAudioDialog = false
                            }
                        )
                    }
                }
            }
        }

        // Subtitle Track Picker
        if (showSubtitleDialog) {
            TrackOrEpisodeModal(
                title = "Subtitle Tracks",
                onDismiss = { showSubtitleDialog = false }
            ) {
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    item(key = "sub-off") {
                        ModalOptionRow(
                            title = "Off",
                            subtitle = null,
                            selected = currentSubtitleTrackId == -1,
                            onClick = {
                                userToggledSubtitles = true
                                mediaPlayer.spuTrack = -1
                                currentSubtitleTrackId = -1
                                showSubtitleDialog = false
                            }
                        )
                    }
                    items(selectableSubtitles, key = { it.id }) { track ->
                        ModalOptionRow(
                            title = track.name,
                            subtitle = null,
                            selected = track.id == currentSubtitleTrackId,
                            onClick = {
                                userToggledSubtitles = true
                                preferredSubtitleTrackId = track.id
                                mediaPlayer.spuTrack = track.id
                                currentSubtitleTrackId = track.id
                                showSubtitleDialog = false
                            }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DvdRemotePadOverlay(
    modifier: Modifier = Modifier,
    onUp: () -> Unit,
    onDown: () -> Unit,
    onLeft: () -> Unit,
    onRight: () -> Unit,
    onOk: () -> Unit,
    onMenu: () -> Unit
) {
    Column(
        modifier = modifier
            .clip(RoundedCornerShape(18.dp))
            .background(Color(0xBB10121B))
            .border(1.dp, Color.White.copy(alpha = 0.22f), RoundedCornerShape(18.dp))
            .padding(14.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Text("DVD Remote", color = Color(0xFF93C5FD), fontSize = 11.sp, fontWeight = FontWeight.Bold)
        PlayerIconButton(
            icon = Icons.Default.KeyboardArrowUp,
            contentDescription = "DVD Up",
            sizeDp = 42,
            onClick = onUp
        )
        Row(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            PlayerIconButton(
                icon = Icons.Default.KeyboardArrowLeft,
                contentDescription = "DVD Left",
                sizeDp = 42,
                onClick = onLeft
            )
            PlayerPillButton(label = "OK", isPrimary = true, onClick = onOk)
            PlayerIconButton(
                icon = Icons.Default.KeyboardArrowRight,
                contentDescription = "DVD Right",
                sizeDp = 42,
                onClick = onRight
            )
        }
        PlayerIconButton(
            icon = Icons.Default.KeyboardArrowDown,
            contentDescription = "DVD Down",
            sizeDp = 42,
            onClick = onDown
        )
        PlayerPillButton(label = "Disc Home Menu", icon = Icons.Default.Home, onClick = onMenu)
    }
}

@Composable
private fun AudioSyncControl(
    delayMs: Long,
    onDecrease: () -> Unit,
    onReset: () -> Unit,
    onIncrease: () -> Unit
) {
    val sign = if (delayMs > 0) "+" else ""
    var labelFocused by remember { mutableStateOf(false) }
    Row(
        modifier = Modifier
            .clip(RoundedCornerShape(22.dp))
            .background(Color.White.copy(alpha = 0.12f))
            .border(1.dp, Color.White.copy(alpha = 0.22f), RoundedCornerShape(22.dp))
            .padding(horizontal = 6.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp)
    ) {
        AudioSyncStepButton(
            label = "-",
            enabled = delayMs > DriveSettings.MIN_AUDIO_DELAY_MS,
            onClick = onDecrease
        )
        Text(
            text = "Audio Sync: $sign${delayMs}ms",
            color = Color.White,
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier
                .clip(RoundedCornerShape(14.dp))
                .background(if (labelFocused) Color(0xFF3B82F6) else Color.Transparent)
                .border(
                    width = if (labelFocused) 2.dp else 0.dp,
                    color = if (labelFocused) Color.White else Color.Transparent,
                    shape = RoundedCornerShape(14.dp)
                )
                .onFocusChanged { labelFocused = it.isFocused }
                .focusable()
                .clickable(onClick = onReset)
                .padding(horizontal = 8.dp, vertical = 5.dp)
        )
        AudioSyncStepButton(
            label = "+",
            enabled = delayMs < DriveSettings.MAX_AUDIO_DELAY_MS,
            onClick = onIncrease
        )
    }
}

@Composable
private fun AudioSyncStepButton(
    label: String,
    enabled: Boolean,
    onClick: () -> Unit
) {
    var focused by remember { mutableStateOf(false) }
    Box(
        modifier = Modifier
            .size(30.dp)
            .clip(CircleShape)
            .background(
                when {
                    focused -> Color(0xFF3B82F6)
                    enabled -> Color.White.copy(alpha = 0.18f)
                    else -> Color.White.copy(alpha = 0.06f)
                }
            )
            .border(
                width = if (focused) 2.dp else 0.dp,
                color = if (focused) Color.White else Color.Transparent,
                shape = CircleShape
            )
            .onFocusChanged { focused = it.isFocused }
            .focusable(enabled)
            .clickable(enabled = enabled, onClick = onClick),
        contentAlignment = Alignment.Center
    ) {
        Text(
            text = label,
            color = if (enabled) Color.White else Color.White.copy(alpha = 0.35f),
            fontSize = 15.sp,
            fontWeight = FontWeight.Bold
        )
    }
}

@Composable
internal fun PlayerIconButton(
    icon: ImageVector,
    contentDescription: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    isPrimary: Boolean = false,
    sizeDp: Int = 46,
    onClick: () -> Unit
) {
    var focused by remember { mutableStateOf(false) }
    Box(
        modifier = modifier
            .size(sizeDp.dp)
            .clip(CircleShape)
            .background(
                when {
                    focused -> Color(0xFF3B82F6)
                    isPrimary -> Color.White
                    else -> Color.White.copy(alpha = 0.14f)
                }
            )
            .border(
                width = if (focused) 2.5.dp else 0.dp,
                color = if (focused) Color.White else Color.Transparent,
                shape = CircleShape
            )
            .onFocusChanged { focused = it.isFocused }
            .focusable(enabled)
            .clickable(enabled = enabled, onClick = onClick),
        contentAlignment = Alignment.Center
    ) {
        Icon(
            imageVector = icon,
            contentDescription = contentDescription,
            tint = when {
                !enabled -> Color.White.copy(alpha = 0.3f)
                focused -> Color.White
                isPrimary -> Color.Black
                else -> Color.White
            },
            modifier = Modifier.size((sizeDp * 0.5f).dp)
        )
    }
}

@Composable
internal fun PlayerPillButton(
    label: String,
    icon: ImageVector? = null,
    isPrimary: Boolean = false,
    enabled: Boolean = true,
    onClick: () -> Unit
) {
    var focused by remember { mutableStateOf(false) }
    Row(
        modifier = Modifier
            .clip(RoundedCornerShape(22.dp))
            .background(
                when {
                    focused -> Color(0xFF3B82F6)
                    isPrimary -> Color(0xFF1D4ED8).copy(alpha = 0.7f)
                    else -> Color.White.copy(alpha = 0.14f)
                }
            )
            .border(
                width = if (focused) 2.5.dp else 1.dp,
                color = if (focused) Color.White else Color.White.copy(alpha = 0.2f),
                shape = RoundedCornerShape(22.dp)
            )
            .onFocusChanged { focused = it.isFocused }
            .focusable(enabled)
            .clickable(enabled = enabled, onClick = onClick)
            .padding(horizontal = 14.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        if (icon != null) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = if (enabled) Color.White else Color.White.copy(alpha = 0.35f),
                modifier = Modifier.size(18.dp)
            )
        }
        Text(
            text = label,
            color = if (enabled) Color.White else Color.White.copy(alpha = 0.35f),
            fontSize = 13.sp,
            fontWeight = FontWeight.SemiBold
        )
    }
}

@Composable
private fun TrackOrEpisodeModal(
    title: String,
    onDismiss: () -> Unit,
    content: @Composable () -> Unit
) {
    val closeFocus = remember { FocusRequester() }
    LaunchedEffect(Unit) {
        delay(40L)
        runCatching { closeFocus.requestFocus() }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.72f))
            .padding(48.dp),
        contentAlignment = Alignment.Center
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth(0.55f)
                .fillMaxHeight(0.8f)
                .clip(RoundedCornerShape(18.dp))
                .background(Color(0xFF141621))
                .border(1.dp, Color.White.copy(alpha = 0.15f), RoundedCornerShape(18.dp))
                .padding(20.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Text(title, color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
                PlayerIconButton(
                    icon = Icons.Default.Close,
                    contentDescription = "Close",
                    modifier = Modifier.focusRequester(closeFocus),
                    onClick = onDismiss
                )
            }
            Spacer(Modifier.height(14.dp))
            Box(modifier = Modifier.weight(1f)) {
                content()
            }
        }
    }
}

@Composable
private fun ModalOptionRow(
    title: String,
    subtitle: String?,
    selected: Boolean,
    onClick: () -> Unit
) {
    var focused by remember { mutableStateOf(false) }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(
                when {
                    focused -> Color(0xFF2563EB).copy(alpha = 0.45f)
                    selected -> Color(0xFF1D4ED8).copy(alpha = 0.28f)
                    else -> Color.White.copy(alpha = 0.06f)
                }
            )
            .border(
                width = if (focused) 2.dp else 1.dp,
                color = if (focused) Color.White else Color.Transparent,
                shape = RoundedCornerShape(10.dp)
            )
            .onFocusChanged { focused = it.isFocused }
            .focusable()
            .clickable(onClick = onClick)
            .padding(horizontal = 14.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(title, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
            if (!subtitle.isNullOrBlank()) {
                Text(subtitle, color = Color.White.copy(alpha = 0.65f), fontSize = 12.sp)
            }
        }
        if (selected) {
            Text("ACTIVE", color = Color(0xFF60A5FA), fontSize = 11.sp, fontWeight = FontWeight.Bold)
        }
    }
}

internal fun formatDuration(seconds: Double): String {
    val total = seconds.toInt().coerceAtLeast(0)
    val h = total / 3600
    val m = (total % 3600) / 60
    val s = total % 60
    return if (h > 0) {
        String.format(Locale.US, "%d:%02d:%02d", h, m, s)
    } else {
        String.format(Locale.US, "%d:%02d", m, s)
    }
}

internal tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}
