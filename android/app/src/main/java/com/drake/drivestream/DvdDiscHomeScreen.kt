package com.drake.drivestream

import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Album
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.VideoLibrary
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import coil.compose.AsyncImage
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import org.videolan.libvlc.LibVLC
import org.videolan.libvlc.Media
import org.videolan.libvlc.MediaPlayer
import org.videolan.libvlc.util.VLCVideoLayout
import java.util.Locale
import java.util.concurrent.Executors

@Composable
fun DvdDiscHomeScreen(
    item: MediaItem,
    onClose: () -> Unit,
    onLaunchPlayback: (ActiveTvPlayback) -> Unit
) {
    val context = LocalContext.current
    val proxy = remember(context) { LocalStreamProxy.getInstance(context).also { it.ensureStarted() } }
    val proxyStatus by proxy.lastProxyStatus.collectAsState()
    val metadataService = remember(context) { MetadataService.getInstance(context) }
    val playbackStore = remember(context) { PlaybackStore.getInstance(context) }
    val progressMap by playbackStore.progressByFileId.collectAsState()

    var catalog by remember(item.file.effectiveId) { mutableStateOf<DvdDiscCatalog?>(null) }
    var discMenus by remember(item.file.effectiveId) { mutableStateOf<DvdDiscMenus?>(null) }
    var showVirtualMenu by remember(item.file.effectiveId) { mutableStateOf(false) }
    var tvMazeEpisodes by remember(item.file.effectiveId) { mutableStateOf<Map<Int, ShowMetadata>>(emptyMap()) }
    var isLoading by remember(item.file.effectiveId) { mutableStateOf(true) }
    var errorMessage by remember(item.file.effectiveId) { mutableStateOf<String?>(null) }
    var reloadTick by remember { mutableIntStateOf(0) }

    val primaryFocus = remember { FocusRequester() }
    val discHeaderTitle = remember(item) {
        val disc = item.discLabel
        if (!disc.isNullOrBlank()) "${item.showTitle} • $disc" else item.showTitle
    }
    val seasonForTvMaze = remember(item) {
        item.parsed.season ?: run {
            val d = item.discLabel?.lowercase(Locale.US).orEmpty()
            if (d == "disc 1" || d.endsWith("• disc 1")) 1 else null
        }
    }

    fun progressKey(pgc: DvdPgcItem): String = "${item.file.effectiveId}#vts${pgc.vtsNumber}pgc${pgc.pgcIndex}"

    fun pgcLabel(pgc: DvdPgcItem, isEpisode: Boolean, extraIdx: Int): String {
        if (isEpisode && pgc.episodeNumber != null) {
            val matchedTitle = tvMazeEpisodes[pgc.episodeNumber]?.episodeTitle
            return if (!matchedTitle.isNullOrBlank()) "Episode ${pgc.episodeNumber} • $matchedTitle"
            else "Episode ${pgc.episodeNumber}"
        }
        return "Extra / Promo $extraIdx"
    }

    fun makeEpisode(pgc: DvdPgcItem, isEpisode: Boolean, extraIdx: Int): PlayerEpisode {
        val label = pgcLabel(pgc, isEpisode, extraIdx)
        val epMeta = if (isEpisode && pgc.episodeNumber != null) tvMazeEpisodes[pgc.episodeNumber] else null
        return PlayerEpisode(
            id = progressKey(pgc),
            title = "$discHeaderTitle • $label",
            shortTitle = label,
            subtitle = "${pgc.formattedDuration} • ${pgc.formattedSize}",
            episodeCode = if (isEpisode) pgc.episodeNumber?.let { "Ep $it" } else "Extra",
            stillUrl = epMeta?.stillUrl ?: item.stillUrl,
            streamUrl = proxy.virtualPgcUrl(item.file.effectiveId, pgc.vtsNumber, pgc.pgcIndex),
            isIso = true,
            isPgcVirtualStream = true,
            knownDurationSec = pgc.durationSeconds,
            dvdChapters = pgc.chapters,
            dvdAudioStreams = pgc.audioStreams,
            clearProxyOnClose = false
        )
    }

    fun launchPgc(cat: DvdDiscCatalog, target: DvdPgcItem) {
        val queue = buildList {
            cat.episodes.forEach { add(makeEpisode(it, isEpisode = true, extraIdx = 0)) }
            cat.extras.forEachIndexed { idx, extra -> add(makeEpisode(extra, isEpisode = false, extraIdx = idx + 1)) }
        }
        val targetId = progressKey(target)
        val initial = queue.firstOrNull { it.id == targetId } ?: return
        onLaunchPlayback(ActiveTvPlayback(episodes = queue, initialEpisode = initial))
    }

    fun launchOriginalAnimatedMenu() {
        val ep = PlayerEpisode(
            id = item.file.effectiveId,
            title = discHeaderTitle,
            shortTitle = "Animated DVD Menu",
            subtitle = item.file.formattedSize,
            episodeCode = item.discLabel,
            stillUrl = item.stillUrl,
            isIso = true,
            isPgcVirtualStream = false,
            clearProxyOnClose = false
        )
        onLaunchPlayback(ActiveTvPlayback(episodes = listOf(ep), initialEpisode = ep))
    }

    BackHandler(enabled = !showVirtualMenu) {
        proxy.clearCache()
        onClose()
    }

    val loadedMenus = discMenus
    val startMenu = loadedMenus?.startMenu
    if (showVirtualMenu && loadedMenus != null && startMenu != null) {
        VirtualDvdMenuOverlay(
            fileId = item.file.effectiveId,
            discTitle = discHeaderTitle,
            catalog = catalog ?: DvdDiscCatalog(item.file.effectiveId, null, emptyList(), null, emptyList()),
            menus = loadedMenus,
            initialMenu = startMenu,
            onSelectPgc = { pgc ->
                showVirtualMenu = false
                catalog?.let { launchPgc(it, pgc) }
            },
            onClose = { showVirtualMenu = false }
        )
        return
    }

    DisposableEffect(item.file.effectiveId) {
        onDispose { }
    }

    LaunchedEffect(item.file.effectiveId, reloadTick) {
        isLoading = true
        errorMessage = null
        try {
            val (scanned, matched) = coroutineScope {
                val catJob = async { proxy.scanDiscCatalog(item.file.effectiveId) }
                val metaJob = async {
                    seasonForTvMaze?.let { metadataService.seasonEpisodes(item.showTitle, it) }.orEmpty()
                }
                catJob.await() to metaJob.await()
            }
            catalog = scanned
            tvMazeEpisodes = matched
            discMenus = runCatching { proxy.scanDiscMenus(item.file.effectiveId, scanned.primaryVts) }.getOrNull()
            isLoading = false
        } catch (e: Exception) {
            errorMessage = e.message ?: "Failed to read DVD .IFO tables"
            isLoading = false
        }
    }

    LaunchedEffect(isLoading) {
        if (!isLoading) {
            delay(50L)
            runCatching { primaryFocus.requestFocus() }
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(Color(0xFF0A0A0F))
    ) {
        // Top Header Bar
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(Color(0xFF10121B))
                .padding(horizontal = 36.dp, vertical = 16.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            TvIconCircleButton(
                icon = Icons.AutoMirrored.Filled.ArrowBack,
                contentDescription = "Back",
                onClick = {
                    proxy.clearCache()
                    onClose()
                }
            )
            Spacer(Modifier.width(16.dp))
            Text(
                text = discHeaderTitle,
                color = Color.White,
                fontSize = 24.sp,
                fontWeight = FontWeight.Bold,
                modifier = Modifier.weight(1f),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Box(
                modifier = Modifier
                    .clip(RoundedCornerShape(8.dp))
                    .background(Color(0xFFD97706))
                    .padding(horizontal = 10.dp, vertical = 4.dp)
            ) {
                Text("DVD ISO • DISC HOME", color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.Bold)
            }
        }

        LazyColumn(
            modifier = Modifier.weight(1f),
            contentPadding = PaddingValues(horizontal = 36.dp, vertical = 20.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            // Backdrop / Poster Banner + Primary Actions
            item(key = "disc-banner") {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(20.dp),
                    verticalAlignment = Alignment.Top
                ) {
                    Box(
                        modifier = Modifier
                            .width(116.dp)
                            .height(174.dp)
                            .clip(RoundedCornerShape(12.dp))
                            .background(Color.White.copy(alpha = 0.08f))
                    ) {
                        if (!item.posterUrl.isNullOrBlank()) {
                            AsyncImage(
                                model = item.posterUrl,
                                contentDescription = item.showTitle,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.fillMaxSize()
                            )
                        } else {
                            Icon(
                                imageVector = Icons.Default.Album,
                                contentDescription = null,
                                tint = Color(0xFFD97706),
                                modifier = Modifier.align(Alignment.Center).size(44.dp)
                            )
                        }
                    }

                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Text(
                            text = discHeaderTitle,
                            color = Color.White,
                            fontSize = 26.sp,
                            fontWeight = FontWeight.Bold
                        )
                        val metaLine = listOfNotNull(
                            item.file.formattedSize,
                            catalog?.let { "${it.episodes.size} episodes" }?.takeIf { !it.startsWith("0 ") },
                            catalog?.let { "${it.extras.size} extras" }?.takeIf { !it.startsWith("0 ") }
                        ).joinToString(" • ")
                        if (metaLine.isNotEmpty()) {
                            Text(metaLine, color = Color(0xFF9CA3AF), fontSize = 13.sp)
                        }
                        if (!item.overview.isNullOrBlank()) {
                            Text(
                                text = item.overview.orEmpty(),
                                color = Color(0xFFD1D5DB),
                                fontSize = 13.sp,
                                maxLines = 3,
                                overflow = TextOverflow.Ellipsis
                            )
                        }

                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            val loadedCatalog = catalog
                            if (loadedCatalog != null && loadedCatalog.episodes.isNotEmpty()) {
                                TvActionButton(
                                    label = "Play All",
                                    icon = Icons.Default.PlayArrow,
                                    isPrimary = true,
                                    modifier = Modifier.focusRequester(primaryFocus),
                                    onClick = { launchPgc(loadedCatalog, loadedCatalog.episodes[0]) }
                                )
                            }
                            TvActionButton(
                                label = "Open Original Animated DVD Menu (VLC)",
                                icon = Icons.Default.Album,
                                modifier = if (loadedCatalog == null || loadedCatalog.episodes.isEmpty()) {
                                    Modifier.focusRequester(primaryFocus)
                                } else Modifier,
                                onClick = { launchOriginalAnimatedMenu() }
                            )
                            if (discMenus?.startMenu != null) {
                                TvActionButton(
                                    label = "Virtual DVD Menu",
                                    icon = Icons.Default.VideoLibrary,
                                    onClick = { showVirtualMenu = true }
                                )
                            }
                        }
                    }
                }
            }

            if (isLoading) {
                item(key = "loading") {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(14.dp))
                            .background(Color(0xFF141621))
                            .padding(20.dp),
                        horizontalArrangement = Arrangement.spacedBy(14.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        CircularProgressIndicator(color = Color(0xFFD97706), modifier = Modifier.size(26.dp))
                        Column {
                            Text("Scanning DVD .IFO tables…", color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                            Text(proxyStatus, color = Color(0xFF9CA3AF), fontSize = 12.sp)
                        }
                    }
                }
            } else if (!errorMessage.isNullOrBlank()) {
                item(key = "error") {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(14.dp))
                            .background(Color(0xFF7F1D1D).copy(alpha = 0.45f))
                            .padding(18.dp),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(errorMessage.orEmpty(), color = Color.White, fontSize = 14.sp, modifier = Modifier.weight(1f))
                        Spacer(Modifier.width(12.dp))
                        TvActionButton(
                            label = "Retry",
                            icon = Icons.Default.Refresh,
                            isPrimary = true,
                            onClick = { reloadTick += 1 }
                        )
                    }
                }
            } else {
                val cat = catalog
                if (cat != null && cat.episodes.isNotEmpty()) {
                    item(key = "episodes-header") {
                        Text(
                            text = "Episodes (${cat.episodes.size})",
                            color = Color.White,
                            fontSize = 19.sp,
                            fontWeight = FontWeight.Bold
                        )
                    }
                    itemsIndexed(cat.episodes, key = { _, pgc -> "ep-${pgc.id}" }) { _, pgc ->
                        val epMeta = pgc.episodeNumber?.let { tvMazeEpisodes[it] }
                        DvdPgcTvRow(
                            title = pgcLabel(pgc, isEpisode = true, extraIdx = 0),
                            subtitle = epMeta?.overview,
                            pgc = pgc,
                            progress = progressMap[progressKey(pgc)],
                            isEpisode = true,
                            onClick = { launchPgc(cat, pgc) }
                        )
                    }
                }

                if (cat != null && cat.extras.isNotEmpty()) {
                    item(key = "extras-header") {
                        Text(
                            text = "Extras & Promos (${cat.extras.size})",
                            color = Color.White,
                            fontSize = 19.sp,
                            fontWeight = FontWeight.Bold,
                            modifier = Modifier.padding(top = 6.dp)
                        )
                    }
                    itemsIndexed(cat.extras, key = { _, pgc -> "ex-${pgc.id}" }) { idx, pgc ->
                        DvdPgcTvRow(
                            title = pgcLabel(pgc, isEpisode = false, extraIdx = idx + 1),
                            subtitle = String.format(Locale.US, "VTS %02d • PGC %d", pgc.vtsNumber, pgc.pgcIndex),
                            pgc = pgc,
                            progress = progressMap[progressKey(pgc)],
                            isEpisode = false,
                            onClick = { launchPgc(cat, pgc) }
                        )
                    }
                }

                if (cat == null || cat.isEmpty) {
                    item(key = "empty-ifo") {
                        Text(
                            text = "No .IFO episode tables found. Use 'Open Original Animated DVD Menu (VLC)' above.",
                            color = Color(0xFF9CA3AF),
                            fontSize = 14.sp
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DvdPgcTvRow(
    title: String,
    subtitle: String?,
    pgc: DvdPgcItem,
    progress: PlaybackProgress?,
    isEpisode: Boolean,
    onClick: () -> Unit
) {
    var focused by remember { mutableStateOf(false) }
    val hasCommentary = pgc.audioStreams.any { it.isCommentary }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(if (focused) Color(0xFF1E2640) else Color(0xFF141621))
            .border(
                width = if (focused) 2.5.dp else 1.dp,
                color = if (focused) Color.White else Color.White.copy(alpha = 0.08f),
                shape = RoundedCornerShape(12.dp)
            )
            .onFocusChanged { focused = it.isFocused }
            .focusable()
            .clickable(onClick = onClick)
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(48.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(if (isEpisode) Color(0xFFD97706).copy(alpha = 0.22f) else Color(0xFF2563EB).copy(alpha = 0.22f)),
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    imageVector = if (isEpisode) Icons.Default.PlayArrow else Icons.Default.VideoLibrary,
                    contentDescription = null,
                    tint = if (isEpisode) Color(0xFFFBBF24) else Color(0xFF60A5FA),
                    modifier = Modifier.size(26.dp)
                )
            }

            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(
                    text = title,
                    color = Color.White,
                    fontSize = 16.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(pgc.formattedDuration, color = Color(0xFFFBBF24), fontSize = 12.sp, fontWeight = FontWeight.Bold)
                    if (pgc.chapters.size > 1) {
                        Text("• ${pgc.chapters.size} chapters", color = Color(0xFF9CA3AF), fontSize = 12.sp)
                    }
                    Text("• ${pgc.formattedSize}", color = Color(0xFF9CA3AF), fontSize = 12.sp)
                    if (hasCommentary) {
                        Text("• Commentary", color = Color(0xFF60A5FA), fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
                if (!subtitle.isNullOrBlank()) {
                    Text(
                        text = subtitle,
                        color = Color(0xFF9CA3AF),
                        fontSize = 12.sp,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            }
        }

        if (progress != null && progress.isInProgress) {
            LinearProgressIndicator(
                progress = { progress.fraction.toFloat() },
                modifier = Modifier.fillMaxWidth().height(4.dp).clip(RoundedCornerShape(2.dp)),
                color = Color(0xFFD97706),
                trackColor = Color.White.copy(alpha = 0.2f)
            )
        }
    }
}

@Composable
private fun VirtualDvdMenuOverlay(
    fileId: String,
    discTitle: String,
    catalog: DvdDiscCatalog,
    menus: DvdDiscMenus,
    initialMenu: DvdMenuPgc,
    onSelectPgc: (DvdPgcItem) -> Unit,
    onClose: () -> Unit
) {
    val context = LocalContext.current
    val mainHandler = remember { Handler(Looper.getMainLooper()) }
    val proxy = remember(context) { LocalStreamProxy.getInstance(context).also { it.ensureStarted() } }
    var currentMenu by remember { mutableStateOf(initialMenu) }
    var isLoading by remember { mutableStateOf(true) }
    var showOutlines by remember { mutableStateOf(true) }
    var toast by remember { mutableStateOf<String?>(null) }
    var isDisposed by remember { mutableStateOf(false) }

    val libVlc = remember(context) {
        LibVLC(context, arrayListOf("--network-caching=1000", "--aout=android_audiotrack", "--no-sub-autodetect-file"))
    }
    val mediaPlayer = remember(libVlc) { MediaPlayer(libVlc) }
    val vlcExecutor = remember(libVlc) {
        Executors.newSingleThreadExecutor { r -> Thread(r, "VLC-Menu").apply { isDaemon = true } }
    }

    fun playMenu(menu: DvdMenuPgc) {
        isLoading = true
        val url = proxy.virtualMenuUrl(fileId, menu.vtsNumber, menu.menuPgcIndex)
        val media = Media(libVlc, Uri.parse(url)).apply {
            addOption(":network-caching=1000")
            addOption(":no-sub-autodetect-file")
        }
        vlcExecutor.execute {
            if (isDisposed) {
                runCatching { media.release() }
                return@execute
            }
            runCatching { mediaPlayer.stop() }
            if (isDisposed) {
                runCatching { media.release() }
                return@execute
            }
            mediaPlayer.media = media
            media.release()
            mediaPlayer.play()
        }
    }

    fun handleButton(btn: DvdMenuButton) {
        when (val action = btn.action) {
            is DvdMenuAction.LinkMenuPgc -> {
                val next = menus.menus.firstOrNull {
                    it.vtsNumber == currentMenu.vtsNumber && it.menuPgcIndex == action.pgcIndex
                }
                if (next != null) {
                    currentMenu = next
                    playMenu(next)
                } else {
                    toast = "Submenu not found — use quick bar below"
                }
            }
            is DvdMenuAction.JumpVtsTitle -> {
                val idx = action.titleNumber - 1
                val ep = catalog.episodes.getOrNull(idx)
                if (ep != null) onSelectPgc(ep)
                else toast = "Button → Title ${action.titleNumber} — pick episode below"
            }
            is DvdMenuAction.JumpGlobalTitle -> {
                val ptr = menus.titleTable.firstOrNull { it.globalTitle == action.titleNumber }
                val candidates = if (ptr != null) (catalog.episodes + catalog.extras).filter { it.vtsNumber == ptr.vtsNumber } else emptyList()
                val match = ptr?.let { candidates.getOrNull(it.vtsTitleNumber - 1) }
                    ?: catalog.episodes.getOrNull(action.titleNumber - 1)
                if (match != null) onSelectPgc(match)
                else toast = "Button → Title ${action.titleNumber} — pick episode below"
            }
            is DvdMenuAction.JumpRootMenu -> {
                val target = action.vtsNumber?.let { vts ->
                    menus.menus.firstOrNull { it.vtsNumber == vts && it.menuType == 0x03 }
                } ?: menus.startMenu
                if (target != null) {
                    currentMenu = target
                    playMenu(target)
                }
            }
            is DvdMenuAction.LinkCell, is DvdMenuAction.Unknown -> {
                toast = "Complex disc command — use quick bar below"
            }
        }
    }

    BackHandler(enabled = true) { onClose() }

    LaunchedEffect(toast) {
        if (toast != null) {
            delay(2_000L)
            toast = null
        }
    }

    DisposableEffect(mediaPlayer) {
        isDisposed = false
        mediaPlayer.setEventListener { ev ->
            mainHandler.post {
                if (isDisposed) return@post
                when (ev.type) {
                    MediaPlayer.Event.Playing -> isLoading = false
                    MediaPlayer.Event.EndReached -> if (!isDisposed) playMenu(currentMenu)
                    MediaPlayer.Event.EncounteredError -> {
                        isLoading = false
                        toast = "Could not play menu VOB — use quick bar below"
                    }
                }
            }
        }
        onDispose {
            isDisposed = true
            mediaPlayer.setEventListener(null)
            proxy.abortActiveStreams()
            runCatching { mediaPlayer.detachViews() }
            vlcExecutor.execute {
                runCatching { mediaPlayer.stop() }
                runCatching { mediaPlayer.release() }
                runCatching { libVlc.release() }
            }
            vlcExecutor.shutdown()
        }
    }

    Box(modifier = Modifier.fillMaxSize().background(Color.Black)) {
        AndroidView(
            factory = { ctx ->
                VLCVideoLayout(ctx).also { layout ->
                    mediaPlayer.attachViews(layout, null, false, false)
                    layout.post {
                        if (!isDisposed) playMenu(initialMenu)
                    }
                }
            },
            update = {},
            modifier = Modifier.fillMaxSize()
        )

        // D-Pad-focusable button hitboxes aligned to aspect-fit video frame
        BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
            val containerW = maxWidth.value
            val containerH = maxHeight.value
            val videoAspect = 720f / maxOf(currentMenu.frameHeight, 1).toFloat()
            val containerAspect = if (containerH > 0f) containerW / containerH else videoAspect
            val fitW = if (containerAspect > videoAspect) containerH * videoAspect else containerW
            val fitH = if (containerAspect > videoAspect) containerH else containerW / videoAspect
            val offX = (containerW - fitW) / 2f
            val offY = (containerH - fitH) / 2f

            currentMenu.buttons.forEach { btn ->
                var focused by remember(currentMenu.id, btn.index) { mutableStateOf(false) }
                Box(
                    modifier = Modifier
                        .offset(x = (offX + btn.normX * fitW).dp, y = (offY + btn.normY * fitH).dp)
                        .width(maxOf(btn.normW * fitW, 36f).dp)
                        .height(maxOf(btn.normH * fitH, 28f).dp)
                        .clip(RoundedCornerShape(6.dp))
                        .background(
                            when {
                                focused -> Color(0xFFD97706).copy(alpha = 0.28f)
                                showOutlines -> Color(0xFFD97706).copy(alpha = 0.1f)
                                else -> Color.Transparent
                            }
                        )
                        .border(
                            width = if (focused) 3.dp else if (showOutlines) 1.5.dp else 0.dp,
                            color = if (focused) Color.White else if (showOutlines) Color(0xFFD97706).copy(alpha = 0.75f) else Color.Transparent,
                            shape = RoundedCornerShape(6.dp)
                        )
                        .onFocusChanged { focused = it.isFocused }
                        .focusable()
                        .clickable { handleButton(btn) }
                ) {
                    if (showOutlines || focused) {
                        Text(
                            text = "${btn.index}",
                            color = Color.White,
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Bold,
                            modifier = Modifier
                                .padding(2.dp)
                                .clip(RoundedCornerShape(6.dp))
                                .background(Color(0xFFD97706))
                                .padding(horizontal = 4.dp, vertical = 1.dp)
                        )
                    }
                }
            }
        }

        if (isLoading) {
            CircularProgressIndicator(
                color = Color(0xFFD97706),
                modifier = Modifier.align(Alignment.Center)
            )
        }

        toast?.let { msg ->
            Box(
                modifier = Modifier
                    .align(Alignment.Center)
                    .clip(RoundedCornerShape(16.dp))
                    .background(Color.Black.copy(alpha = 0.82f))
                    .padding(horizontal = 16.dp, vertical = 8.dp)
            ) {
                Text(msg, color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
            }
        }

        // Top bar
        Row(
            modifier = Modifier
                .align(Alignment.TopStart)
                .fillMaxWidth()
                .background(Color.Black.copy(alpha = 0.55f))
                .padding(horizontal = 24.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            TvActionButton(label = "List View", icon = Icons.AutoMirrored.Filled.ArrowBack, onClick = onClose)
            Text(
                text = "$discTitle • ${currentMenu.roleLabel}",
                color = Color.White,
                fontSize = 16.sp,
                fontWeight = FontWeight.Bold,
                modifier = Modifier.weight(1f),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            TvActionButton(
                label = if (showOutlines) "Hide Hitboxes" else "Show Hitboxes",
                onClick = { showOutlines = !showOutlines }
            )
            if (menus.menus.size > 1) {
                TvActionButton(
                    label = "Next Menu",
                    onClick = {
                        val curIdx = menus.menus.indexOfFirst { it.id == currentMenu.id }
                        val next = menus.menus[(curIdx + 1) % menus.menus.size]
                        currentMenu = next
                        playMenu(next)
                    }
                )
            }
        }

        // Quick-bar at bottom for complex GPRM DVD menus
        LazyRow(
            modifier = Modifier
                .align(Alignment.BottomStart)
                .fillMaxWidth()
                .background(Color.Black.copy(alpha = 0.72f))
                .padding(horizontal = 24.dp, vertical = 12.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            catalog.episodes.firstOrNull()?.let { first ->
                item(key = "vm-playall") {
                    TvActionButton(label = "Play All", icon = Icons.Default.PlayArrow, isPrimary = true) {
                        onSelectPgc(first)
                    }
                }
            }
            itemsIndexed(catalog.episodes, key = { _, ep -> "vm-${ep.id}" }) { _, ep ->
                TvActionButton(label = "Ep ${ep.episodeNumber ?: (ep.pgcIndex + 1)}") {
                    onSelectPgc(ep)
                }
            }
            itemsIndexed(catalog.extras, key = { _, ex -> "vm-ex-${ex.id}" }) { idx, ex ->
                TvActionButton(label = "Extra ${idx + 1}") {
                    onSelectPgc(ex)
                }
            }
        }
    }
}
