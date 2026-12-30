package com.drake.drivestream

import android.content.Context
import android.net.Uri
import android.webkit.CookieManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.util.LinkedHashMap
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

class LocalStreamProxy private constructor(private val appContext: Context) {

    private val authManager = AuthManager.getInstance(appContext)
    private val client = OkHttpClient.Builder()
        .connectTimeout(30, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .followRedirects(true)
        .followSslRedirects(true)
        .retryOnConnectionFailure(true)
        .build()

    private val serverLock = Any()
    private val connCounter = AtomicLong(0L)
    private val hlsCounter = AtomicLong(0L)
    private val activeSockets = ConcurrentHashMap<Long, Socket>()
    private val activeCalls = ConcurrentHashMap<Long, Call>()

    // 1 MB aligned LRU block cache (max 48 MB total) for fast DVD ISO random-access reads
    private val cacheLock = Object()
    private var activeCacheFileId: String? = null
    private var cachedBytes: Long = 0L
    private val blockCache = LinkedHashMap<String, ByteArray>(64, 0.75f, true)
    private val inFlightBlocks = HashSet<String>()
    private val fileSizes = HashMap<String, Long>()
    private val isoStructureCache = HashMap<String, IsoDiscStructure>()
    private val isoCatalogCache = HashMap<String, DvdDiscCatalog>()
    private val isoAllPgcsCache = HashMap<String, Map<Int, List<DvdPgcItem>>>()
    private val isoMenusCache = HashMap<String, DvdDiscMenus>()

    data class IsoVobSegment(
        val fileName: String,
        val byteOffset: Long,
        val byteLength: Long
    )

    data class IsoTitleSet(
        val vtsNumber: Int,
        val segments: List<IsoVobSegment>,
        val totalBytes: Long
    )

    data class IsoDiscStructure(
        val titles: List<IsoTitleSet>,
        val ifosByVts: Map<Int, List<IsoVobSegment>>,
        val menuVobsByVts: Map<Int, List<IsoVobSegment>> = emptyMap(),
        val vmgIfo: List<IsoVobSegment> = emptyList(),
        val vmgMenuVob: List<IsoVobSegment> = emptyList()
    )

    private data class PgcRoute(
        val fileId: String,
        val vtsNumber: Int,
        val pgcIndex: Int
    )

    private data class MenuRoute(
        val fileId: String,
        val vtsNumber: Int,
        val menuPgcIndex: Int
    )

    data class HlsHeaderSession(
        val referer: String,
        val origin: String,
        val userAgent: String,
        val cookie: String = "",
        val extraHeaders: Map<String, String> = emptyMap()
    )

    private data class StreamTarget(
        val fileId: String,
        val isIso: Boolean
    )

    private data class ByteRange(
        val start: Long,
        val end: Long,
        val isPartial: Boolean
    )

    private data class ParsedRangeSpec(
        val start: Long?,
        val end: Long?,
        val suffix: Long?,
        val hasHeader: Boolean
    )

    private val hlsSessions = ConcurrentHashMap<String, HlsHeaderSession>()

    @Volatile
    private var serverSocket: ServerSocket? = null

    private val _lastProxyStatus = MutableStateFlow("Proxy idle")
    val lastProxyStatus: StateFlow<String> = _lastProxyStatus.asStateFlow()
    val lastStatus: StateFlow<String> get() = lastProxyStatus

    fun start() {
        ensureStarted()
    }

    fun ensureStarted(): Boolean {
        synchronized(serverLock) {
            val current = serverSocket
            if (current != null && !current.isClosed) {
                return true
            }
            return try {
                val loopAddr = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))
                val socket = ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress(loopAddr, PORT), 64)
                }
                serverSocket = socket
                _lastProxyStatus.value = "Proxy :$PORT ready"
                Thread({ acceptLoop(socket) }, "DriveProxy-Accept").apply {
                    isDaemon = true
                    start()
                }
                true
            } catch (e: Exception) {
                _lastProxyStatus.value = "Proxy bind failed: ${e.message ?: e.javaClass.simpleName}"
                false
            }
        }
    }

    fun streamUrl(fileId: String, isIso: Boolean = false): String {
        ensureStarted()
        val encoded = Uri.encode(fileId)
        val suffix = if (isIso && !fileId.lowercase(Locale.US).endsWith(".iso")) ".iso" else ""
        return "http://127.0.0.1:$PORT/stream/$encoded$suffix"
    }

    fun virtualPgcUrl(fileId: String, vtsNumber: Int, pgcIndex: Int): String {
        ensureStarted()
        return "http://127.0.0.1:$PORT/iso/${Uri.encode(fileId)}/vts/$vtsNumber/pgc/$pgcIndex.vob"
    }

    fun virtualMenuUrl(fileId: String, vtsNumber: Int, menuPgcIndex: Int): String {
        ensureStarted()
        return "http://127.0.0.1:$PORT/iso/${Uri.encode(fileId)}/menu/$vtsNumber/$menuPgcIndex.vob"
    }

    fun clearCache() {
        synchronized(cacheLock) {
            blockCache.clear()
            cachedBytes = 0L
            activeCacheFileId = null
            isoStructureCache.clear()
            isoCatalogCache.clear()
            isoAllPgcsCache.clear()
            isoMenusCache.clear()
            cacheLock.notifyAll()
        }
    }

    // Close in-flight proxy sockets and upstream Drive calls immediately so LibVLC stop() never hangs.
    fun abortActiveStreams() {
        activeCalls.values.toList().forEach { call ->
            runCatching { call.cancel() }
        }
        activeCalls.clear()
        activeSockets.values.toList().forEach { sock ->
            runCatching { sock.close() }
        }
        activeSockets.clear()
    }

    suspend fun scanDiscCatalog(fileId: String): DvdDiscCatalog = withContext(Dispatchers.IO) {
        scanDiscCatalogBlocking(fileId)
    }

    suspend fun scanDiscMenus(fileId: String, primaryVts: Int? = null): DvdDiscMenus = withContext(Dispatchers.IO) {
        scanDiscMenusBlocking(fileId, primaryVts)
    }

    private fun scanDiscMenusBlocking(fileId: String, primaryVts: Int?): DvdDiscMenus {
        synchronized(cacheLock) {
            isoMenusCache[fileId]?.let { return it }
        }
        val structure = scanIsoStructureBlocking(fileId)
        val resolvedPrimaryVts = primaryVts ?: runCatching { scanDiscCatalogBlocking(fileId).primaryVts }.getOrNull()
        _lastProxyStatus.value = "Scanning DVD menu screens & buttons…"

        fun readSegments(segs: List<IsoVobSegment>, maxBytes: Long): ByteArray {
            val total = segs.sumOf { it.byteLength }
            if (total <= 0L || total > maxBytes) return ByteArray(0)
            val baos = ByteArrayOutputStream(total.toInt())
            for (seg in segs) {
                val chunk = readIsoBytes(fileId, seg.byteOffset, seg.byteLength.toInt()) ?: continue
                baos.write(chunk)
            }
            return baos.toByteArray()
        }

        var titleTable = emptyList<DvdTitlePointer>()
        val allMenus = mutableListOf<DvdMenuPgc>()

        if (structure.vmgIfo.isNotEmpty()) {
            val vmgData = readSegments(structure.vmgIfo, 4L * 1024L * 1024L)
            titleTable = DvdIfoParser.parseVmgTitleTable(vmgData)
            val vmgVobTotal = structure.vmgMenuVob.sumOf { it.byteLength }
            if (vmgVobTotal > 0L) {
                allMenus.addAll(DvdIfoParser.parseMenuPgciUt(0, vmgData, vmgVobTotal))
            }
        }

        val orderedVts = structure.menuVobsByVts.keys.sortedWith { a, b ->
            when {
                a == resolvedPrimaryVts -> -1
                b == resolvedPrimaryVts -> 1
                else -> a.compareTo(b)
            }
        }
        for (vtsNum in orderedVts) {
            val ifoSegs = structure.ifosByVts[vtsNum].orEmpty()
            val vobSegs = structure.menuVobsByVts[vtsNum].orEmpty()
            if (ifoSegs.isEmpty() || vobSegs.isEmpty()) continue
            val ifoData = readSegments(ifoSegs, 4L * 1024L * 1024L)
            val vobTotal = vobSegs.sumOf { it.byteLength }
            allMenus.addAll(DvdIfoParser.parseMenuPgciUt(vtsNum, ifoData, vobTotal))
        }

        val chunkSize = 512L * 1024L
        val maxProbeBytes = 4L * 1024L * 1024L
        var scannedCount = 0
        for (idx in allMenus.indices) {
            if (scannedCount >= 24) break
            val menu = allMenus[idx]
            val menuVobSegs = if (menu.vtsNumber == 0) structure.vmgMenuVob else structure.menuVobsByVts[menu.vtsNumber].orEmpty()
            if (menuVobSegs.isEmpty()) continue
            val isoSlices = mapCellsToIsoSegments(menu.cells, menuVobSegs)
            if (isoSlices.isEmpty()) continue
            scannedCount += 1

            var probed = 0L
            for (slice in isoSlices) {
                var offsetInSlice = 0L
                while (offsetInSlice < slice.byteLength && probed < maxProbeBytes) {
                    val take = minOf(chunkSize, minOf(slice.byteLength - offsetInSlice, maxProbeBytes - probed)).toInt()
                    val alignedTake = (take / 2048) * 2048
                    if (alignedTake < 2048) break
                    val sample = readIsoBytes(fileId, slice.byteOffset + offsetInSlice, alignedTake) ?: break
                    if (sample.isEmpty()) break
                    val buttons = DvdIfoParser.parsePciButtons(sample, menu.frameHeight)
                    if (buttons.isNotEmpty()) {
                        allMenus[idx] = menu.copy(buttons = buttons)
                        probed = maxProbeBytes
                        break
                    }
                    offsetInSlice += alignedTake.toLong()
                    probed += alignedTake.toLong()
                }
                if (probed >= maxProbeBytes) break
            }
        }

        val startMenu = DvdIfoParser.pickStartMenu(allMenus, resolvedPrimaryVts)
        val result = DvdDiscMenus(allMenus, titleTable, startMenu)
        synchronized(cacheLock) {
            if (activeCacheFileId == fileId || activeCacheFileId == null) {
                isoMenusCache[fileId] = result
            }
        }
        _lastProxyStatus.value = if (startMenu != null) "Menu ready (${allMenus.size} screens)" else "No DVD menu screens found"
        return result
    }

    private fun scanDiscCatalogBlocking(fileId: String): DvdDiscCatalog {
        synchronized(cacheLock) {
            isoCatalogCache[fileId]?.let { return it }
        }
        val structure = scanIsoStructureBlocking(fileId)
        _lastProxyStatus.value = "Parsing DVD .IFO episode tables…"

        val pgcsByVts = HashMap<Int, List<DvdPgcItem>>()
        for (title in structure.titles) {
            val vtsNum = title.vtsNumber
            val ifoSegs = structure.ifosByVts[vtsNum].orEmpty()
            if (ifoSegs.isEmpty()) continue
            val ifoSize = ifoSegs.sumOf { it.byteLength }
            if (ifoSize < 0x204 || ifoSize > 4L * 1024L * 1024L) continue
            val baos = ByteArrayOutputStream(ifoSize.toInt())
            for (seg in ifoSegs) {
                val chunk = readIsoBytes(fileId, seg.byteOffset, seg.byteLength.toInt()) ?: continue
                baos.write(chunk)
            }
            val parsed = DvdIfoParser.parseVtsIfo(vtsNum, baos.toByteArray(), title.totalBytes)
            if (parsed.isNotEmpty()) {
                pgcsByVts[vtsNum] = parsed
            }
        }

        val catalog = DvdIfoParser.buildDiscCatalog(fileId, pgcsByVts)
        synchronized(cacheLock) {
            if (activeCacheFileId == fileId || activeCacheFileId == null) {
                isoCatalogCache[fileId] = catalog
                isoAllPgcsCache[fileId] = pgcsByVts
            }
        }
        _lastProxyStatus.value = "Disc ready: ${catalog.episodes.size} ep, ${catalog.extras.size} extras"
        return catalog
    }

    private fun scanIsoStructureBlocking(fileId: String): IsoDiscStructure {
        synchronized(cacheLock) {
            isoStructureCache[fileId]?.let { return it }
        }
        ensureCacheForFile(fileId)
        _lastProxyStatus.value = "Scanning DVD VIDEO_TS structure…"
        val totalSize = ensureTotalSize(fileId) ?: return IsoDiscStructure(emptyList(), emptyMap())
        val reader = KotlinIsoDiscReader(totalSize) { offset, length ->
            readIsoBytes(fileId, offset, length) ?: ByteArray(0)
        }
        val structure = reader.scanStructure()
        synchronized(cacheLock) {
            if (activeCacheFileId == fileId || activeCacheFileId == null) {
                isoStructureCache[fileId] = structure
            }
        }
        return structure
    }

    private fun readIsoBytes(fileId: String, offset: Long, length: Int): ByteArray? {
        if (offset < 0L || length <= 0) return ByteArray(0)
        val totalSize = ensureTotalSize(fileId) ?: return null
        if (offset >= totalSize) return ByteArray(0)
        val clampedLen = minOf(length.toLong(), totalSize - offset).toInt()
        val out = ByteArrayOutputStream(clampedLen)
        var pos = offset
        val endExclusive = offset + clampedLen.toLong()
        while (pos < endExclusive) {
            val blockIndex = pos / BLOCK_SIZE
            val offInBlock = (pos % BLOCK_SIZE).toInt()
            val block = getOrFetchBlock(fileId, blockIndex) ?: break
            if (offInBlock >= block.size) break
            val take = minOf(block.size - offInBlock, (endExclusive - pos).toInt())
            out.write(block, offInBlock, take)
            pos += take.toLong()
        }
        return out.toByteArray()
    }

    fun registerHlsSession(
        referer: String,
        origin: String,
        userAgent: String,
        cookie: String = "",
        extraHeaders: Map<String, String> = emptyMap()
    ): String {
        val id = hlsCounter.incrementAndGet()
        val sid = id.toString()
        hlsSessions[sid] = HlsHeaderSession(
            referer = referer.trim(),
            origin = origin.trim(),
            userAgent = userAgent.trim(),
            cookie = cookie.trim(),
            extraHeaders = extraHeaders
        )
        if (hlsSessions.size > 32) {
            val minKeep = (id - 16).coerceAtLeast(0L)
            hlsSessions.keys.removeAll { key -> (key.toLongOrNull() ?: 0L) < minKeep }
        }
        return sid
    }

    fun hlsStreamUrl(targetUrl: String, sid: String): String {
        ensureStarted()
        return "http://127.0.0.1:$PORT/hls?sid=${Uri.encode(sid)}&u=${Uri.encode(targetUrl)}"
    }

    // MARK: - Block Cache

    private fun ensureCacheForFile(fileId: String) {
        synchronized(cacheLock) {
            if (activeCacheFileId != null && activeCacheFileId != fileId) {
                blockCache.clear()
                cachedBytes = 0L
                isoStructureCache.clear()
                isoCatalogCache.clear()
                isoAllPgcsCache.clear()
                isoMenusCache.clear()
            }
            activeCacheFileId = fileId
        }
    }

    private fun recordFileSize(fileId: String, totalSize: Long) {
        if (totalSize <= 0L) return
        synchronized(cacheLock) {
            fileSizes[fileId] = totalSize
        }
    }

    private fun knownFileSize(fileId: String): Long? {
        synchronized(cacheLock) {
            return fileSizes[fileId]
        }
    }

    private fun cacheKey(fileId: String, blockIndex: Long): String = "$fileId:$blockIndex"

    private fun getOrFetchBlock(fileId: String, blockIndex: Long): ByteArray? {
        ensureCacheForFile(fileId)
        val key = cacheKey(fileId, blockIndex)

        synchronized(cacheLock) {
            blockCache[key]?.let { return it }
            while (key in inFlightBlocks) {
                try {
                    cacheLock.wait(20_000L)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    return null
                }
                if (activeCacheFileId != fileId) return null
                blockCache[key]?.let { return it }
            }
            inFlightBlocks.add(key)
        }

        val blockStart = blockIndex * BLOCK_SIZE
        val knownTotal = knownFileSize(fileId)
        val blockEnd = if (knownTotal != null && knownTotal > 0L) {
            if (blockStart >= knownTotal) {
                synchronized(cacheLock) {
                    inFlightBlocks.remove(key)
                    cacheLock.notifyAll()
                }
                return null
            }
            minOf(blockStart + BLOCK_SIZE - 1L, knownTotal - 1L)
        } else {
            blockStart + BLOCK_SIZE - 1L
        }

        var fetched: ByteArray? = null
        try {
            val result = executeDriveRangeGet(fileId, "bytes=$blockStart-$blockEnd", method = "GET")
            if (result != null) {
                val (data, totalSize) = result
                if (totalSize != null && totalSize > 0L) {
                    recordFileSize(fileId, totalSize)
                }
                fetched = data
            }
        } finally {
            synchronized(cacheLock) {
                if (fetched != null && fetched.size <= BLOCK_SIZE && activeCacheFileId == fileId) {
                    val previous = blockCache.put(key, fetched)
                    if (previous != null) {
                        cachedBytes -= previous.size.toLong()
                    }
                    cachedBytes += fetched.size.toLong()
                    evictOldBlocksLocked()
                }
                inFlightBlocks.remove(key)
                cacheLock.notifyAll()
            }
        }
        return fetched
    }

    private fun evictOldBlocksLocked() {
        val iter = blockCache.entries.iterator()
        while (cachedBytes > MAX_CACHE_BYTES && iter.hasNext()) {
            val entry = iter.next()
            cachedBytes -= entry.value.size.toLong()
            iter.remove()
        }
    }

    private fun executeDriveRangeGet(
        fileId: String,
        rangeHeader: String,
        method: String
    ): Pair<ByteArray, Long?>? {
        val driveUrl =
            "https://www.googleapis.com/drive/v3/files/${Uri.encode(fileId)}?alt=media&acknowledgeAbuse=true&supportsAllDrives=true"
        var attempt = 0
        while (attempt < 2) {
            val token = try {
                if (attempt == 0) authManager.getValidAccessToken() else runBlocking(Dispatchers.IO) { authManager.refreshAccessToken() }
            } catch (e: Exception) {
                _lastProxyStatus.value = "OAuth token error: ${e.message ?: "unauthorized"}"
                return null
            }

            val builder = Request.Builder()
                .url(driveUrl)
                .header("Authorization", "Bearer $token")
                .header("Range", rangeHeader)
                .header("Accept-Encoding", "identity")
            if (method == "HEAD") builder.head() else builder.get()

            client.newCall(builder.build()).execute().use { response ->
                if (response.code == 401 && attempt == 0) {
                    attempt += 1
                    return@use
                }
                if (!response.isSuccessful && response.code != 206) {
                    _lastProxyStatus.value = "Proxy :$PORT -> Drive HTTP ${response.code}"
                    return null
                }
                val contentRange = response.header("Content-Range")
                val totalSize = parseTotalFromContentRange(contentRange)
                    ?: if (response.code == 200) response.header("Content-Length")?.toLongOrNull() else null
                val bytes = if (method == "HEAD") ByteArray(0) else response.body?.bytes() ?: ByteArray(0)
                return bytes to totalSize
            }
        }
        return null
    }

    private fun ensureTotalSize(fileId: String): Long? {
        knownFileSize(fileId)?.let { return it }
        // Fetch block 0 once so both totalSize and ISO PVD / UDF AVDP are warm in RAM.
        val block0 = getOrFetchBlock(fileId, 0L)
        knownFileSize(fileId)?.let { return it }
        return block0?.size?.toLong()?.takeIf { it > 0L }
    }

    // MARK: - Accept Loop & Request Handling

    private fun acceptLoop(socket: ServerSocket) {
        while (!socket.isClosed) {
            try {
                val clientConn = socket.accept()
                val id = connCounter.incrementAndGet()
                Thread({ handleConnection(id, clientConn) }, "DriveProxy-Conn-$id").apply {
                    isDaemon = true
                    start()
                }
            } catch (_: IOException) {
                if (socket.isClosed) break
            } catch (e: Exception) {
                if (!socket.isClosed) {
                    _lastProxyStatus.value = "Proxy accept error: ${e.message ?: "unknown"}"
                }
            }
        }
    }

    private fun handleConnection(connId: Long, clientConn: Socket) {
        activeSockets[connId] = clientConn
        clientConn.use { socket ->
            try {
                socket.soTimeout = 15_000
                socket.tcpNoDelay = true

                val input = BufferedInputStream(socket.getInputStream(), 8 * 1024)
                val headerText = readHttpHeaderBlock(input) ?: return
                val lines = headerText.split("\r\n")
                if (lines.isEmpty()) return

                val requestParts = lines[0].split(" ")
                if (requestParts.size < 2) return
                val method = requestParts[0].uppercase(Locale.US)
                val rawTarget = requestParts[1]
                if (method != "GET" && method != "HEAD") {
                    writeSimpleResponse(socket.getOutputStream(), 405, "Method Not Allowed")
                    return
                }

                val headers = HashMap<String, String>()
                for (i in 1 until lines.size) {
                    val line = lines[i]
                    val colon = line.indexOf(':')
                    if (colon > 0) {
                        val name = line.substring(0, colon).trim().lowercase(Locale.US)
                        val value = line.substring(colon + 1).trim()
                        headers[name] = value
                    }
                }

                if (rawTarget.startsWith("/hls")) {
                    handleHlsProxy(connId, socket, method, rawTarget, headers)
                    return
                }

                extractMenuRoute(rawTarget)?.let { menuRoute ->
                    handleIsoMenuVob(connId, socket, method, menuRoute, headers["range"])
                    return
                }

                extractPgcRoute(rawTarget)?.let { pgcRoute ->
                    handleIsoPgcVob(connId, socket, method, pgcRoute, headers["range"])
                    return
                }

                val target = extractStreamTarget(rawTarget)
                if (target == null) {
                    writeSimpleResponse(socket.getOutputStream(), 400, "Bad Request")
                    return
                }

                handleDriveStream(connId, socket, method, target, headers["range"])
            } catch (_: IOException) {
                // Client (LibVLC) frequently closes a range socket early when probing headers/IFOs.
            } catch (e: Exception) {
                _lastProxyStatus.value = "Proxy :$PORT -> Error: ${e.message ?: e.javaClass.simpleName}"
            } finally {
                activeCalls.remove(connId)
                activeSockets.remove(connId)
            }
        }
    }

    private fun handleDriveStream(
        connId: Long,
        socket: Socket,
        method: String,
        target: StreamTarget,
        rawRangeHeader: String?
    ) {
        ensureCacheForFile(target.fileId)
        val rangeSpec = parseRangeSpec(rawRangeHeader)
        val contentTypeOverride = if (target.isIso) "application/x-iso9660-image" else null
        val fallbackContentType = contentTypeOverride ?: "video/x-matroska"

        if (method == "HEAD") {
            val totalSize = ensureTotalSize(target.fileId)
            if (totalSize == null || totalSize <= 0L) {
                writeSimpleResponse(socket.getOutputStream(), 502, "Bad Gateway")
                return
            }
            val byteRange = resolveByteRange(rangeSpec, totalSize)
            if (byteRange == null) {
                writeRangeNotSatisfiable(socket.getOutputStream(), totalSize)
                return
            }
            _lastProxyStatus.value = "Proxy :$PORT -> Drive HEAD 200 (${formatBytes(totalSize)})"
            writeBinaryHeaders(
                out = socket.getOutputStream(),
                statusCode = if (byteRange.isPartial) 206 else 200,
                contentType = fallbackContentType,
                contentLength = byteRange.end - byteRange.start + 1L,
                contentRange = if (byteRange.isPartial) "bytes ${byteRange.start}-${byteRange.end}/$totalSize" else null
            )
            return
        }

        val isSmallBounded = rangeSpec.start != null && rangeSpec.end != null &&
            rangeSpec.end >= rangeSpec.start && (rangeSpec.end - rangeSpec.start + 1L) <= MAX_CACHE_SERVE_RANGE
        val isSuffixRange = rangeSpec.suffix != null && rangeSpec.suffix > 0L

        if (isSmallBounded || isSuffixRange) {
            val totalSize = ensureTotalSize(target.fileId)
            if (totalSize == null || totalSize <= 0L) {
                writeSimpleResponse(socket.getOutputStream(), 502, "Bad Gateway")
                return
            }
            val byteRange = resolveByteRange(rangeSpec, totalSize)
            if (byteRange == null) {
                writeRangeNotSatisfiable(socket.getOutputStream(), totalSize)
                return
            }
            if ((byteRange.end - byteRange.start + 1L) <= MAX_CACHE_SERVE_RANGE) {
                serveRangeFromCache(
                    socket = socket,
                    fileId = target.fileId,
                    byteRange = byteRange,
                    totalSize = totalSize,
                    contentType = fallbackContentType
                )
                return
            }
        }

        val upstreamRange = rawRangeHeader?.takeIf { it.isNotBlank() } ?: "bytes=0-"
        val driveUrl =
            "https://www.googleapis.com/drive/v3/files/${Uri.encode(target.fileId)}?alt=media&acknowledgeAbuse=true&supportsAllDrives=true"
        socket.soTimeout = 0

        var attempt = 0
        while (attempt < 2) {
            val token = try {
                if (attempt == 0) authManager.getValidAccessToken() else runBlocking(Dispatchers.IO) { authManager.refreshAccessToken() }
            } catch (e: Exception) {
                _lastProxyStatus.value = "OAuth token error: ${e.message ?: "unauthorized"}"
                writeSimpleResponse(socket.getOutputStream(), 401, "Unauthorized")
                return
            }

            val req = Request.Builder()
                .url(driveUrl)
                .header("Authorization", "Bearer $token")
                .header("Range", upstreamRange)
                .header("Accept-Encoding", "identity")
                .get()
                .build()

            var retry = false
            val call = client.newCall(req)
            activeCalls[connId] = call
            try {
                call.execute().use { response ->
                    if (response.code == 401 && attempt == 0) {
                        retry = true
                        return@use
                    }
                    val totalFromResp = parseTotalFromContentRange(response.header("Content-Range"))
                        ?: if (response.code == 200) response.header("Content-Length")?.toLongOrNull() else null
                    if (totalFromResp != null && totalFromResp > 0L) {
                        recordFileSize(target.fileId, totalFromResp)
                    }
                    forwardBinaryResponse(
                        socket = socket,
                        method = method,
                        response = response,
                        fallbackContentType = fallbackContentType,
                        label = if (target.isIso) "ISO" else "Drive",
                        logContentSize = true,
                        contentTypeOverride = contentTypeOverride
                    )
                }
            } finally {
                activeCalls.remove(connId, call)
            }
            if (!retry) return
            attempt += 1
        }
    }

    private fun serveRangeFromCache(
        socket: Socket,
        fileId: String,
        byteRange: ByteRange,
        totalSize: Long,
        contentType: String
    ) {
        val length = byteRange.end - byteRange.start + 1L
        val out = socket.getOutputStream()
        writeBinaryHeaders(
            out = out,
            statusCode = if (byteRange.isPartial) 206 else 200,
            contentType = contentType,
            contentLength = length,
            contentRange = if (byteRange.isPartial) "bytes ${byteRange.start}-${byteRange.end}/$totalSize" else null
        )

        var pos = byteRange.start
        while (pos <= byteRange.end) {
            val blockIndex = pos / BLOCK_SIZE
            val offsetInBlock = (pos % BLOCK_SIZE).toInt()
            val block = getOrFetchBlock(fileId, blockIndex) ?: break
            if (offsetInBlock >= block.size) break
            val copyLen = minOf(block.size - offsetInBlock, (byteRange.end - pos + 1L).toInt())
            out.write(block, offsetInBlock, copyLen)
            pos += copyLen.toLong()
        }
        out.flush()
    }

    private fun handleHlsProxy(
        connId: Long,
        socket: Socket,
        method: String,
        rawTarget: String,
        headers: Map<String, String>
    ) {
        val parsed = runCatching { Uri.parse("http://localhost$rawTarget") }.getOrNull()
        val sid = parsed?.getQueryParameter("sid").orEmpty()
        val targetUrl = parsed?.getQueryParameter("u").orEmpty()
        if (targetUrl.isBlank() ||
            (!targetUrl.startsWith("http://", ignoreCase = true) &&
                !targetUrl.startsWith("https://", ignoreCase = true))
        ) {
            writeSimpleResponse(socket.getOutputStream(), 400, "Bad Request")
            return
        }

        val session = hlsSessions[sid]
        val reqBuilder = Request.Builder()
            .url(targetUrl)
            .header("Accept-Encoding", "identity")

        headers["range"]?.takeIf { it.isNotBlank() }?.let { reqBuilder.header("Range", it) }
        session?.extraHeaders?.forEach { (k, v) ->
            if (k.isNotBlank() && v.isNotBlank()) {
                reqBuilder.header(k, v)
            }
        }
        session?.referer?.takeIf { it.isNotBlank() }?.let { reqBuilder.header("Referer", it) }
        session?.origin?.takeIf { it.isNotBlank() }?.let { reqBuilder.header("Origin", it) }
        session?.userAgent?.takeIf { it.isNotBlank() }?.let { reqBuilder.header("User-Agent", it) }
        val refCookie = session?.referer?.takeIf { it.isNotBlank() }?.let { refUrl ->
            runCatching { CookieManager.getInstance().getCookie(refUrl) }.getOrNull()
        }
        val targetCookie = runCatching { CookieManager.getInstance().getCookie(targetUrl) }.getOrNull()
        val cookieHeader = mergeCookieHeaders(session?.cookie, refCookie, targetCookie)
        if (cookieHeader.isNotBlank()) {
            reqBuilder.header("Cookie", cookieHeader)
        }

        if (method == "HEAD") {
            reqBuilder.head()
        } else {
            reqBuilder.get()
        }

        socket.soTimeout = 0

        val call = client.newCall(reqBuilder.build())
        activeCalls[connId] = call
        try {
            call.execute().use { response ->
            val statusCode = response.code
            if (!response.isSuccessful && statusCode != 206) {
                _lastProxyStatus.value = "Proxy :$PORT -> HLS HTTP $statusCode"
                writeSimpleResponse(socket.getOutputStream(), statusCode, response.message.ifEmpty { "Error" })
                return
            }

            val rawContentType = response.header("Content-Type")?.substringBefore(';')?.trim()?.lowercase(Locale.US)
            val finalUrl = response.request.url
            val finalUrlLower = finalUrl.toString().lowercase(Locale.US)
            val isExplicitM3u8 =
                rawContentType == "application/vnd.apple.mpegurl" ||
                    rawContentType == "application/x-mpegurl" ||
                    rawContentType == "audio/mpegurl" ||
                    rawContentType == "audio/x-mpegurl" ||
                    finalUrlLower.contains(".m3u8")

            if (method == "HEAD" && isExplicitM3u8) {
                _lastProxyStatus.value = "Proxy :$PORT -> HLS HTTP $statusCode"
                val headerBytes = (
                    "HTTP/1.1 200 OK\r\n" +
                        "Content-Type: application/vnd.apple.mpegurl\r\n" +
                        "Connection: close\r\n\r\n"
                    ).toByteArray(StandardCharsets.US_ASCII)
                val out = socket.getOutputStream()
                out.write(headerBytes)
                out.flush()
                return
            }

            val rawStream = response.body?.byteStream() ?: return
            val peekStream = BufferedInputStream(rawStream, 64 * 1024)
            var isPlaylist = isExplicitM3u8
            if (!isPlaylist &&
                headers["range"] == null &&
                (rawContentType.isNullOrBlank() ||
                    rawContentType.startsWith("text/") ||
                    rawContentType == "application/octet-stream")
            ) {
                peekStream.mark(64)
                val headBuf = ByteArray(48)
                val n = peekStream.read(headBuf)
                peekStream.reset()
                if (n > 0) {
                    val headText = String(headBuf, 0, n, StandardCharsets.UTF_8).trimStart('\uFEFF', ' ', '\t', '\r', '\n')
                    if (headText.startsWith("#EXTM3U")) {
                        isPlaylist = true
                    }
                }
            }

            if (isPlaylist) {
                val playlistText = String(peekStream.readBytes(), StandardCharsets.UTF_8)
                val rewritten = rewriteHlsPlaylist(playlistText, finalUrl, sid)
                val rewrittenBytes = rewritten.toByteArray(StandardCharsets.UTF_8)
                _lastProxyStatus.value = "Proxy :$PORT -> HLS HTTP $statusCode"
                val headerBytes = buildString {
                    append("HTTP/1.1 200 OK\r\n")
                    append("Content-Type: application/vnd.apple.mpegurl\r\n")
                    append("Content-Length: ${rewrittenBytes.size}\r\n")
                    append("Connection: close\r\n")
                    append("\r\n")
                }.toByteArray(StandardCharsets.US_ASCII)
                val out = socket.getOutputStream()
                out.write(headerBytes)
                out.write(rewrittenBytes)
                out.flush()
                return
            }

            forwardBinaryResponse(
                socket = socket,
                method = method,
                response = response,
                fallbackContentType = "video/mp2t",
                label = "HLS",
                logContentSize = false,
                bodyStreamOverride = peekStream
            )
            }
        } finally {
            activeCalls.remove(connId, call)
        }
    }

    private fun rewriteHlsPlaylist(playlistText: String, baseUrl: HttpUrl, sid: String): String {
        val uriAttrRegex = Regex("""URI="([^"]+)"""")
        return playlistText.lines().joinToString("\n") { line ->
            val trimmed = line.trim()
            when {
                trimmed.isEmpty() -> line
                trimmed.startsWith("#") -> uriAttrRegex.replace(line) { match ->
                    val rawUri = match.groupValues[1]
                    val abs = baseUrl.resolve(rawUri)?.toString() ?: rawUri
                    if (abs.startsWith("http://", ignoreCase = true) ||
                        abs.startsWith("https://", ignoreCase = true)
                    ) {
                        """URI="${hlsStreamUrl(abs, sid)}""""
                    } else {
                        match.value
                    }
                }
                else -> {
                    val abs = baseUrl.resolve(trimmed)?.toString() ?: trimmed
                    if (abs.startsWith("http://", ignoreCase = true) ||
                        abs.startsWith("https://", ignoreCase = true)
                    ) {
                        hlsStreamUrl(abs, sid)
                    } else {
                        trimmed
                    }
                }
            }
        }
    }

    private fun forwardBinaryResponse(
        socket: Socket,
        method: String,
        response: Response,
        fallbackContentType: String,
        label: String,
        logContentSize: Boolean,
        bodyStreamOverride: BufferedInputStream? = null,
        contentTypeOverride: String? = null
    ) {
        val statusCode = response.code
        if (!response.isSuccessful && statusCode != 206) {
            _lastProxyStatus.value = "Proxy :$PORT -> $label HTTP $statusCode"
            writeSimpleResponse(socket.getOutputStream(), statusCode, response.message.ifEmpty { "Error" })
            return
        }

        val rawContentType = response.header("Content-Type")?.substringBefore(';')?.trim()
        val contentType = contentTypeOverride ?: if (
            !rawContentType.isNullOrBlank() &&
            !rawContentType.equals("application/octet-stream", ignoreCase = true)
        ) {
            rawContentType
        } else {
            fallbackContentType
        }
        val acceptRanges = response.header("Accept-Ranges") ?: "bytes"
        val contentRange = response.header("Content-Range")
        val contentLength = response.header("Content-Length")?.toLongOrNull()
            ?: response.body?.contentLength()?.takeIf { it >= 0L }

        val statusSize = if (logContentSize) formatTotalSize(contentRange, contentLength) else null
        _lastProxyStatus.value = buildString {
            append("Proxy :$PORT -> $label HTTP $statusCode")
            if (!statusSize.isNullOrBlank()) {
                append(" ($statusSize)")
            }
        }

        val out = socket.getOutputStream()
        writeBinaryHeaders(
            out = out,
            statusCode = statusCode,
            contentType = contentType,
            contentLength = contentLength,
            contentRange = contentRange,
            acceptRanges = acceptRanges,
            fallbackReason = response.message.ifEmpty { "OK" }
        )

        if (method == "HEAD") return

        val stream = bodyStreamOverride ?: response.body?.byteStream() ?: return
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val read = stream.read(buffer)
            if (read < 0) break
            if (read > 0) {
                out.write(buffer, 0, read)
            }
        }
        out.flush()
    }

    private fun writeBinaryHeaders(
        out: OutputStream,
        statusCode: Int,
        contentType: String,
        contentLength: Long?,
        contentRange: String?,
        acceptRanges: String = "bytes",
        fallbackReason: String = "OK"
    ) {
        val statusReason = when (statusCode) {
            206 -> "Partial Content"
            200 -> "OK"
            else -> fallbackReason
        }
        val headerBytes = buildString {
            append("HTTP/1.1 $statusCode $statusReason\r\n")
            append("Content-Type: $contentType\r\n")
            append("Accept-Ranges: $acceptRanges\r\n")
            if (contentLength != null && contentLength >= 0L) {
                append("Content-Length: $contentLength\r\n")
            }
            if (!contentRange.isNullOrBlank()) {
                append("Content-Range: $contentRange\r\n")
            }
            append("Connection: close\r\n")
            append("\r\n")
        }.toByteArray(StandardCharsets.US_ASCII)
        out.write(headerBytes)
        out.flush()
    }

    private fun writeRangeNotSatisfiable(out: OutputStream, totalSize: Long) {
        val headers = (
            "HTTP/1.1 416 Range Not Satisfiable\r\n" +
                "Content-Range: bytes */$totalSize\r\n" +
                "Accept-Ranges: bytes\r\n" +
                "Content-Length: 0\r\n" +
                "Connection: close\r\n\r\n"
            ).toByteArray(StandardCharsets.US_ASCII)
        out.write(headers)
        out.flush()
    }

    private fun readHttpHeaderBlock(input: BufferedInputStream): String? {
        val baos = ByteArrayOutputStream(1024)
        var prev1 = 0
        var prev2 = 0
        var prev3 = 0
        while (baos.size() < 32 * 1024) {
            val b = input.read()
            if (b == -1) break
            baos.write(b)
            if (prev3 == '\r'.code && prev2 == '\n'.code && prev1 == '\r'.code && b == '\n'.code) {
                return baos.toString(StandardCharsets.US_ASCII.name())
            }
            prev3 = prev2
            prev2 = prev1
            prev1 = b
        }
        return null
    }

    private fun handleIsoMenuVob(
        connId: Long,
        socket: Socket,
        method: String,
        route: MenuRoute,
        rawRangeHeader: String?
    ) {
        val structure = scanIsoStructureBlocking(route.fileId)
        val menus = scanDiscMenusBlocking(route.fileId, null)
        val menu = menus.menus.firstOrNull { it.vtsNumber == route.vtsNumber && it.menuPgcIndex == route.menuPgcIndex }
        val vobSegs = if (route.vtsNumber == 0) structure.vmgMenuVob else structure.menuVobsByVts[route.vtsNumber].orEmpty()
        if (menu == null || vobSegs.isEmpty()) {
            writeSimpleResponse(socket.getOutputStream(), 404, "Menu Not Found")
            return
        }
        val segments = mapCellsToIsoSegments(menu.cells, vobSegs)
        val label = if (route.vtsNumber == 0) "VMG Menu ${route.menuPgcIndex}" else "VTS ${route.vtsNumber} Menu ${route.menuPgcIndex}"
        serveIsoSegments(connId, socket, method, route.fileId, segments, rawRangeHeader, label)
    }

    private fun handleIsoPgcVob(
        connId: Long,
        socket: Socket,
        method: String,
        route: PgcRoute,
        rawRangeHeader: String?
    ) {
        val structure = scanIsoStructureBlocking(route.fileId)
        scanDiscCatalogBlocking(route.fileId)
        val title = structure.titles.firstOrNull { it.vtsNumber == route.vtsNumber }
        val pgc = synchronized(cacheLock) {
            isoAllPgcsCache[route.fileId]?.get(route.vtsNumber)?.firstOrNull { it.pgcIndex == route.pgcIndex }
        }
        if (title == null || pgc == null) {
            writeSimpleResponse(socket.getOutputStream(), 404, "PGC Not Found")
            return
        }

        val pgcSegments = mapCellsToIsoSegments(pgc.cells, title.segments)
        serveIsoSegments(connId, socket, method, route.fileId, pgcSegments, rawRangeHeader, "VTS ${route.vtsNumber} PGC ${route.pgcIndex}")
    }

    private fun serveIsoSegments(
        connId: Long,
        socket: Socket,
        method: String,
        fileId: String,
        pgcSegments: List<IsoVobSegment>,
        rawRangeHeader: String?,
        label: String
    ) {
        val totalBytes = pgcSegments.sumOf { it.byteLength }
        if (totalBytes <= 0L) {
            writeSimpleResponse(socket.getOutputStream(), 404, "Empty VOB")
            return
        }

        val rangeSpec = parseRangeSpec(rawRangeHeader)
        val byteRange = resolveByteRange(rangeSpec, totalBytes)
        if (byteRange == null) {
            writeRangeNotSatisfiable(socket.getOutputStream(), totalBytes)
            return
        }

        val rangeLen = byteRange.end - byteRange.start + 1L
        val out = socket.getOutputStream()
        writeBinaryHeaders(
            out = out,
            statusCode = if (byteRange.isPartial) 206 else 200,
            contentType = "video/mpeg",
            contentLength = rangeLen,
            contentRange = if (byteRange.isPartial) "bytes ${byteRange.start}-${byteRange.end}/$totalBytes" else null
        )

        if (method == "HEAD") {
            _lastProxyStatus.value = "$label HEAD (${formatBytes(totalBytes)})"
            return
        }

        val slices = mapRangeAcrossSegments(pgcSegments, byteRange.start, byteRange.end)
        if (slices.isEmpty()) return

        socket.soTimeout = 0
        if (rangeLen <= MAX_CACHE_SERVE_RANGE) {
            for ((isoStart, isoEnd) in slices) {
                var pos = isoStart
                while (pos <= isoEnd) {
                    val blockIdx = pos / BLOCK_SIZE
                    val offInBlock = (pos % BLOCK_SIZE).toInt()
                    val block = getOrFetchBlock(fileId, blockIdx) ?: return
                    if (offInBlock >= block.size) return
                    val copyLen = minOf(block.size - offInBlock, (isoEnd - pos + 1L).toInt())
                    out.write(block, offInBlock, copyLen)
                    pos += copyLen.toLong()
                }
            }
            out.flush()
            return
        }

        _lastProxyStatus.value = "Streaming $label (${formatBytes(totalBytes)})"
        val driveUrl =
            "https://www.googleapis.com/drive/v3/files/${Uri.encode(fileId)}?alt=media&acknowledgeAbuse=true&supportsAllDrives=true"
        val buffer = ByteArray(64 * 1024)
        for ((isoStart, isoEnd) in slices) {
            var attempt = 0
            var sliceDone = false
            while (attempt < 2 && !sliceDone) {
                val token = try {
                    if (attempt == 0) authManager.getValidAccessToken()
                    else runBlocking(Dispatchers.IO) { authManager.refreshAccessToken() }
                } catch (_: Exception) {
                    return
                }
                val req = Request.Builder()
                    .url(driveUrl)
                    .header("Authorization", "Bearer $token")
                    .header("Range", "bytes=$isoStart-$isoEnd")
                    .header("Accept-Encoding", "identity")
                    .get()
                    .build()
                var retry = false
                val call = client.newCall(req)
                activeCalls[connId] = call
                try {
                    call.execute().use { response ->
                        if (response.code == 401 && attempt == 0) {
                            retry = true
                            return@use
                        }
                        if (!response.isSuccessful && response.code != 206) {
                            return
                        }
                        val stream = response.body?.byteStream() ?: return
                        while (true) {
                            val n = stream.read(buffer)
                            if (n < 0) break
                            if (n > 0) out.write(buffer, 0, n)
                        }
                        sliceDone = true
                    }
                } finally {
                    activeCalls.remove(connId, call)
                }
                if (retry) attempt += 1 else if (!sliceDone) return
            }
        }
        out.flush()
    }

    private fun extractMenuRoute(rawTarget: String): MenuRoute? {
        val parsed = runCatching { Uri.parse("http://localhost$rawTarget") }.getOrNull() ?: return null
        val path = parsed.path ?: return null
        if (!path.startsWith("/iso/")) return null
        val parts = path.removePrefix("/iso/").split('/').filter { it.isNotEmpty() }
        if (parts.size != 4 || !parts[1].equals("menu", true)) return null
        val fileId = Uri.decode(parts[0])
        val vtsNum = parts[2].toIntOrNull()?.takeIf { it >= 0 } ?: return null
        val menuFile = parts[3].lowercase(Locale.US)
        if (!menuFile.endsWith(".vob")) return null
        val menuIdx = menuFile.removeSuffix(".vob").toIntOrNull()?.takeIf { it >= 0 } ?: return null
        return if (fileId.isNotBlank()) MenuRoute(fileId, vtsNum, menuIdx) else null
    }

    private fun extractPgcRoute(rawTarget: String): PgcRoute? {
        val parsed = runCatching { Uri.parse("http://localhost$rawTarget") }.getOrNull() ?: return null
        val path = parsed.path ?: return null
        if (!path.startsWith("/iso/")) return null
        val parts = path.removePrefix("/iso/").split('/').filter { it.isNotEmpty() }
        if (parts.size != 5 || !parts[1].equals("vts", true) || !parts[3].equals("pgc", true)) {
            return null
        }
        val fileId = Uri.decode(parts[0])
        val vtsNum = parts[2].toIntOrNull()?.takeIf { it > 0 } ?: return null
        val pgcFile = parts[4].lowercase(Locale.US)
        if (!pgcFile.endsWith(".vob")) return null
        val pgcIndex = pgcFile.removeSuffix(".vob").toIntOrNull()?.takeIf { it >= 0 } ?: return null
        return if (fileId.isNotBlank()) PgcRoute(fileId, vtsNum, pgcIndex) else null
    }

    private fun mapCellsToIsoSegments(cells: List<DvdCell>, vtsSegments: List<IsoVobSegment>): List<IsoVobSegment> {
        val merged = mutableListOf<IsoVobSegment>()
        for (cell in cells) {
            if (cell.vtsByteLength <= 0L) continue
            val slices = mapRangeAcrossSegments(
                vtsSegments,
                cell.vtsByteOffset,
                cell.vtsByteOffset + cell.vtsByteLength - 1L
            )
            for ((isoStart, isoEnd) in slices) {
                val len = isoEnd - isoStart + 1L
                val last = merged.lastOrNull()
                if (last != null && last.byteOffset + last.byteLength == isoStart) {
                    merged[merged.lastIndex] = last.copy(byteLength = last.byteLength + len)
                } else {
                    merged.add(IsoVobSegment("PGC", isoStart, len))
                }
            }
        }
        return merged
    }

    private fun mapRangeAcrossSegments(
        segments: List<IsoVobSegment>,
        start: Long,
        end: Long
    ): List<Pair<Long, Long>> {
        val out = mutableListOf<Pair<Long, Long>>()
        var cursor = 0L
        for (seg in segments) {
            val segStart = cursor
            val segEnd = cursor + seg.byteLength - 1L
            cursor += seg.byteLength
            if (segEnd < start) continue
            if (segStart > end) break
            val localStart = maxOf(start, segStart) - segStart
            val localEnd = minOf(end, segEnd) - segStart
            out.add((seg.byteOffset + localStart) to (seg.byteOffset + localEnd))
        }
        return out
    }

    private fun extractStreamTarget(rawTarget: String): StreamTarget? {
        val parsed = runCatching { Uri.parse("http://localhost$rawTarget") }.getOrNull()
        val queryId = parsed?.getQueryParameter("fileId") ?: parsed?.getQueryParameter("id")
        if (!queryId.isNullOrBlank()) {
            val isIso = queryId.lowercase(Locale.US).endsWith(".iso")
            val cleanedId = if (isIso) queryId.dropLast(4) else queryId
            return if (cleanedId.isNotBlank()) StreamTarget(cleanedId, isIso) else null
        }

        val path = parsed?.path ?: rawTarget.substringBefore('?')
        val cleaned = Uri.decode(path.removePrefix("/stream/").removePrefix("/"))
        if (cleaned.isBlank() || cleaned.contains('/')) return null
        val isIso = cleaned.lowercase(Locale.US).endsWith(".iso")
        val fileId = if (isIso) cleaned.dropLast(4) else cleaned
        return if (fileId.isNotBlank()) StreamTarget(fileId, isIso) else null
    }

    private fun parseRangeSpec(rawHeader: String?): ParsedRangeSpec {
        val header = rawHeader?.trim().orEmpty()
        if (header.isEmpty() || !header.lowercase(Locale.US).startsWith("bytes=")) {
            return ParsedRangeSpec(null, null, null, hasHeader = false)
        }
        val spec = header.substring(6).substringBefore(',').trim()
        val dash = spec.indexOf('-')
        if (dash < 0) {
            return ParsedRangeSpec(null, null, null, hasHeader = false)
        }
        val left = spec.substring(0, dash).trim()
        val right = spec.substring(dash + 1).trim()
        return if (left.isEmpty()) {
            val suffix = right.toLongOrNull()?.takeIf { it > 0L }
            ParsedRangeSpec(null, null, suffix, hasHeader = suffix != null)
        } else {
            val start = left.toLongOrNull()?.takeIf { it >= 0L }
            val end = right.toLongOrNull()?.takeIf { it >= 0L }
            ParsedRangeSpec(start, end, null, hasHeader = start != null)
        }
    }

    private fun resolveByteRange(spec: ParsedRangeSpec, totalSize: Long): ByteRange? {
        if (totalSize <= 0L) return null
        if (!spec.hasHeader) {
            return ByteRange(0L, totalSize - 1L, isPartial = false)
        }
        spec.suffix?.let { suffix ->
            val start = (totalSize - suffix).coerceAtLeast(0L)
            return ByteRange(start, totalSize - 1L, isPartial = true)
        }
        val start = spec.start ?: return ByteRange(0L, totalSize - 1L, isPartial = false)
        if (start >= totalSize) return null
        val end = (spec.end ?: (totalSize - 1L)).coerceAtMost(totalSize - 1L)
        if (end < start) return null
        return ByteRange(start, end, isPartial = true)
    }

    private fun parseTotalFromContentRange(contentRange: String?): Long? {
        val raw = contentRange?.substringAfterLast('/')?.trim() ?: return null
        if (raw == "*") return null
        return raw.toLongOrNull()?.takeIf { it > 0L }
    }

    private fun formatTotalSize(contentRange: String?, contentLength: Long?): String? {
        val totalBytes = parseTotalFromContentRange(contentRange) ?: contentLength
        return totalBytes?.takeIf { it > 0L }?.let(::formatBytes)
    }

    private fun formatBytes(totalBytes: Long): String {
        val mb = totalBytes / (1024.0 * 1024.0)
        return if (mb >= 1024.0) {
            String.format(Locale.US, "%.2f GB", mb / 1024.0)
        } else {
            String.format(Locale.US, "%.0f MB", mb)
        }
    }

    private fun writeSimpleResponse(out: OutputStream, code: Int, reason: String) {
        val headers = "HTTP/1.1 $code $reason\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        out.write(headers.toByteArray(StandardCharsets.US_ASCII))
        out.flush()
    }

    companion object {
        const val PORT = 8765
        const val BLOCK_SIZE = 1024 * 1024
        const val MAX_CACHE_BYTES = 48L * 1024L * 1024L
        private const val MAX_CACHE_SERVE_RANGE = 2L * BLOCK_SIZE

        @Volatile
        private var instance: LocalStreamProxy? = null

        fun getInstance(context: Context): LocalStreamProxy {
            return instance ?: synchronized(this) {
                instance ?: LocalStreamProxy(context.applicationContext).also { instance = it }
            }
        }
    }
}

internal fun mergeCookieHeaders(vararg rawHeaders: String?): String {
    val map = LinkedHashMap<String, String>()
    for (header in rawHeaders) {
        if (header.isNullOrBlank()) continue
        header.split(';').forEach { part ->
            val trimmed = part.trim()
            val eq = trimmed.indexOf('=')
            if (eq > 0) {
                val name = trimmed.substring(0, eq).trim()
                val value = trimmed.substring(eq + 1).trim()
                if (name.isNotEmpty()) {
                    map[name] = value
                }
            }
        }
    }
    return map.entries.joinToString("; ") { "${it.key}=${it.value}" }
}

private class KotlinIsoDiscReader(
    private val totalSize: Long,
    private val readBytes: (offset: Long, length: Int) -> ByteArray
) {
    private data class UdfLongAd(val len: Long, val extType: Int, val block: Long, val partRef: Int)
    private data class UdfFileEntry(val infoLength: Long, val extents: List<Pair<Long, Long>>)
    private data class UdfDirItem(val name: String, val isDir: Boolean, val icb: UdfLongAd)
    private data class IsoDirItem(val name: String, val lba: Long, val length: Long, val isDir: Boolean)

    fun scanStructure(): LocalStreamProxy.IsoDiscStructure {
        val udf = runCatching { scanUdf() }.getOrNull()
        if (udf != null && udf.titles.isNotEmpty()) return udf
        val iso = runCatching { scanIso9660() }.getOrNull()
        if (iso != null && iso.titles.isNotEmpty()) return iso
        return LocalStreamProxy.IsoDiscStructure(emptyList(), emptyMap())
    }

    private fun scanUdf(): LocalStreamProxy.IsoDiscStructure {
        val empty = LocalStreamProxy.IsoDiscStructure(emptyList(), emptyMap())
        val avdpCandidates = listOf(
            256L * SECTOR_SIZE,
            maxOf(totalSize - SECTOR_SIZE, 0L),
            maxOf(totalSize - 257L * SECTOR_SIZE, 0L)
        )
        var mvdsLoc = 0L
        var mvdsLen = 0L
        for (pos in avdpCandidates) {
            if (pos + 32L > totalSize) continue
            val avdp = readBytes(pos, SECTOR_SIZE.toInt())
            if (avdp.size >= 24 && u16le(avdp, 0) == 2) {
                val len = u32le(avdp, 16)
                val loc = u32le(avdp, 20)
                if (len > 0L && loc > 0L) {
                    mvdsLoc = loc
                    mvdsLen = len
                    break
                }
            }
        }
        if (mvdsLoc == 0L) return empty

        val sectorCount = ((mvdsLen + SECTOR_SIZE - 1L) / SECTOR_SIZE).toInt().coerceIn(1, 64)
        val partitions = HashMap<Int, Long>()
        val partMapRefToNum = HashMap<Int, Int>()
        var blockSize = SECTOR_SIZE
        var fsdAd: UdfLongAd? = null

        for (i in 0 until sectorCount) {
            val secOff = mvdsLoc * SECTOR_SIZE + i * SECTOR_SIZE
            if (secOff + SECTOR_SIZE > totalSize) break
            val sec = readBytes(secOff, SECTOR_SIZE.toInt())
            if (sec.size < 16) break
            val tagId = u16le(sec, 0)
            if (tagId == 8) break
            if (tagId == 5 && sec.size >= 196) {
                partitions[u16le(sec, 22)] = u32le(sec, 188)
            } else if (tagId == 6 && sec.size >= 440) {
                val lbs = u32le(sec, 212)
                if (lbs > 0L) blockSize = lbs
                fsdAd = readLongAd(sec, 248)
                val mapLen = u32le(sec, 264).toInt()
                val numMaps = u32le(sec, 268).toInt()
                var mOff = 440
                var refIdx = 0
                while (refIdx < numMaps && mOff + 2 <= sec.size && mOff - 440 < mapLen) {
                    val mapType = u8(sec, mOff)
                    val entryLen = u8(sec, mOff + 1)
                    if (entryLen < 2) break
                    if (mapType == 1 && entryLen >= 6 && mOff + 6 <= sec.size) {
                        partMapRefToNum[refIdx] = u16le(sec, mOff + 4)
                    }
                    mOff += entryLen
                    refIdx += 1
                }
            }
        }

        fun partByteStart(partRef: Int): Long? {
            val partNum = partMapRefToNum[partRef] ?: partRef
            val startSec = partitions[partNum] ?: partitions.values.firstOrNull() ?: return null
            return startSec * SECTOR_SIZE
        }

        val resolvedFsdAd = fsdAd ?: return empty
        val fsdBase = partByteStart(resolvedFsdAd.partRef) ?: return empty
        val fsdOff = fsdBase + resolvedFsdAd.block * blockSize
        if (fsdOff + 416L > totalSize) return empty
        val fsd = readBytes(fsdOff, blockSize.toInt())
        if (fsd.size < 416 || u16le(fsd, 0) != 256) return empty
        val rootIcb = readLongAd(fsd, 400)

        val rootFe = readUdfEntry(rootIcb, blockSize, ::partByteStart) ?: return empty
        val videoTs = readUdfDir(rootFe).firstOrNull { it.isDir && it.name.equals("VIDEO_TS", true) } ?: return empty
        val videoTsFe = readUdfEntry(videoTs.icb, blockSize, ::partByteStart) ?: return empty

        val collected = HashMap<Int, MutableList<Pair<Int, List<LocalStreamProxy.IsoVobSegment>>>>()
        val ifos = HashMap<Int, List<LocalStreamProxy.IsoVobSegment>>()
        val menuVobs = HashMap<Int, List<LocalStreamProxy.IsoVobSegment>>()
        var vmgIfo = emptyList<LocalStreamProxy.IsoVobSegment>()
        var vmgMenuVob = emptyList<LocalStreamProxy.IsoVobSegment>()
        for (entry in readUdfDir(videoTsFe)) {
            if (entry.isDir) continue
            val upper = entry.name.uppercase(Locale.US)
            val vobMatch = VTS_REGEX.matchEntire(upper)
            val ifoMatch = IFO_REGEX.matchEntire(upper)
            val menuVobMatch = MENU_VOB_REGEX.matchEntire(upper)
            val isVmgIfo = upper == "VIDEO_TS.IFO"
            val isVmgVob = upper == "VIDEO_TS.VOB"
            if (vobMatch == null && ifoMatch == null && menuVobMatch == null && !isVmgIfo && !isVmgVob) continue
            val fe = readUdfEntry(entry.icb, blockSize, ::partByteStart) ?: continue
            val segs = fe.extents.map { LocalStreamProxy.IsoVobSegment(upper, it.first, it.second) }
            if (segs.isEmpty()) continue
            when {
                vobMatch != null -> {
                    val vts = vobMatch.groupValues[1].toInt()
                    val part = vobMatch.groupValues[2].toInt()
                    collected.getOrPut(vts) { mutableListOf() }.add(part to segs)
                }
                ifoMatch != null -> ifos[ifoMatch.groupValues[1].toInt()] = segs
                menuVobMatch != null -> menuVobs[menuVobMatch.groupValues[1].toInt()] = segs
                isVmgIfo -> vmgIfo = segs
                isVmgVob -> vmgMenuVob = segs
            }
        }
        return LocalStreamProxy.IsoDiscStructure(buildTitleSets(collected), ifos, menuVobs, vmgIfo, vmgMenuVob)
    }

    private fun readUdfEntry(
        icb: UdfLongAd,
        blockSize: Long,
        partBase: (Int) -> Long?
    ): UdfFileEntry? {
        val base = partBase(icb.partRef) ?: return null
        val feOff = base + icb.block * blockSize
        if (feOff + 176L > totalSize) return null
        val fe = readBytes(feOff, blockSize.toInt())
        if (fe.size < 176) return null
        val tagId = u16le(fe, 0)
        if (tagId != 261 && tagId != 266) return null

        val adType = u16le(fe, 34) and 0x07
        val infoLength = u64le(fe, 56)
        val lEaOff = if (tagId == 266) 208 else 168
        val lAdOff = if (tagId == 266) 212 else 172
        val baseAdOff = if (tagId == 266) 216 else 176
        if (fe.size < baseAdOff) return null

        val lEa = u32le(fe, lEaOff).toInt()
        val lAd = u32le(fe, lAdOff).toInt()
        val adStart = baseAdOff + lEa
        if (adStart < 0 || adStart + lAd > fe.size) return null

        val extents = mutableListOf<Pair<Long, Long>>()
        if (adType == 3) {
            extents.add((feOff + adStart) to minOf(lAd.toLong(), infoLength))
        } else {
            var remaining = infoLength
            var pos = adStart
            var endPos = adStart + lAd
            var buf = fe
            var hops = 0
            while (hops < 16 && remaining > 0L) {
                var continued = false
                when (adType) {
                    0 -> while (pos + 8 <= endPos && remaining > 0L) {
                        val rawLen = u32le(buf, pos)
                        val extType = ((rawLen ushr 30) and 0x03L).toInt()
                        val extLen = rawLen and 0x3FFF_FFFFL
                        val loc = u32le(buf, pos + 4)
                        pos += 8
                        if (extLen == 0L) break
                        if (extType == 3) {
                            val nextOff = base + loc * blockSize
                            if (nextOff + extLen > totalSize) break
                            buf = readBytes(nextOff, minOf(extLen, 65_536L).toInt())
                            pos = 0
                            endPos = buf.size
                            hops += 1
                            continued = true
                            break
                        }
                        if (extType == 0) {
                            val clamped = minOf(extLen, remaining)
                            extents.add((base + loc * blockSize) to clamped)
                            remaining -= clamped
                        }
                    }

                    1 -> while (pos + 16 <= endPos && remaining > 0L) {
                        val ad = readLongAd(buf, pos)
                        pos += 16
                        if (ad.len == 0L) break
                        val adBase = partBase(ad.partRef) ?: continue
                        if (ad.extType == 3) {
                            val nextOff = adBase + ad.block * blockSize
                            if (nextOff + ad.len > totalSize) break
                            buf = readBytes(nextOff, minOf(ad.len, 65_536L).toInt())
                            pos = 0
                            endPos = buf.size
                            hops += 1
                            continued = true
                            break
                        }
                        if (ad.extType == 0) {
                            val clamped = minOf(ad.len, remaining)
                            extents.add((adBase + ad.block * blockSize) to clamped)
                            remaining -= clamped
                        }
                    }

                    2 -> while (pos + 20 <= endPos && remaining > 0L) {
                        val rawLen = u32le(buf, pos)
                        val extType = ((rawLen ushr 30) and 0x03L).toInt()
                        val extLen = rawLen and 0x3FFF_FFFFL
                        val loc = u32le(buf, pos + 12)
                        val pRef = u16le(buf, pos + 16)
                        pos += 20
                        if (extLen == 0L) break
                        if (extType == 0) {
                            val adBase = partBase(pRef) ?: continue
                            val clamped = minOf(extLen, remaining)
                            extents.add((adBase + loc * blockSize) to clamped)
                            remaining -= clamped
                        }
                    }
                }
                if (!continued) break
            }
        }
        return UdfFileEntry(infoLength, extents)
    }

    private fun readUdfDir(entry: UdfFileEntry): List<UdfDirItem> {
        if (entry.infoLength <= 0L || entry.infoLength > 4L * 1024L * 1024L) return emptyList()
        val baos = ByteArrayOutputStream(entry.infoLength.toInt())
        for ((off, len) in entry.extents) {
            baos.write(readBytes(off, len.toInt()))
        }
        val buf = baos.toByteArray()
        val items = mutableListOf<UdfDirItem>()
        var pos = 0
        while (pos + 38 <= buf.size) {
            if (u16le(buf, pos) != 257) break
            val chars = u8(buf, pos + 18)
            val lFi = u8(buf, pos + 19)
            val icb = readLongAd(buf, pos + 20)
            val lIu = u16le(buf, pos + 36)
            val fiStart = pos + 38 + lIu
            val fidLen = (38 + lIu + lFi + 3) and 3.inv()
            if (fidLen <= 0 || fiStart + lFi > buf.size) break
            val isDeleted = (chars and 0x04) != 0
            val isParent = (chars and 0x08) != 0
            val isDir = (chars and 0x02) != 0
            if (!isDeleted && !isParent && lFi > 0) {
                val name = decodeDString(buf, fiStart, lFi)
                if (name.isNotEmpty()) items.add(UdfDirItem(name, isDir, icb))
            }
            pos += fidLen
        }
        return items
    }

    private fun decodeDString(data: ByteArray, offset: Int, length: Int): String {
        if (length < 2) return ""
        return when (u8(data, offset)) {
            8 -> String(data, offset + 1, length - 1, Charsets.ISO_8859_1)
            16 -> String(data, offset + 1, length - 1, Charsets.UTF_16BE)
            else -> ""
        }
    }

    private fun scanIso9660(): LocalStreamProxy.IsoDiscStructure {
        val empty = LocalStreamProxy.IsoDiscStructure(emptyList(), emptyMap())
        val pvdOff = 16L * SECTOR_SIZE
        if (pvdOff + SECTOR_SIZE > totalSize) return empty
        val pvd = readBytes(pvdOff, SECTOR_SIZE.toInt())
        if (pvd.size < 190 || u8(pvd, 0) != 1 || String(pvd, 1, 5, Charsets.US_ASCII) != "CD001") {
            return empty
        }
        val blockSize = maxOf(u16le(pvd, 128).toLong(), SECTOR_SIZE)
        val rootLba = u32le(pvd, 158)
        val rootLen = u32le(pvd, 166)
        if (rootLen <= 0L || rootLen > 4L * 1024L * 1024L) return empty

        val videoTs = readIsoDir(rootLba, rootLen, blockSize)
            .firstOrNull { it.isDir && it.name.equals("VIDEO_TS", true) } ?: return empty

        val byName = HashMap<String, MutableList<LocalStreamProxy.IsoVobSegment>>()
        for (item in readIsoDir(videoTs.lba, videoTs.length, blockSize)) {
            if (item.isDir) continue
            val upper = item.name.uppercase(Locale.US)
            byName.getOrPut(upper) { mutableListOf() }.add(
                LocalStreamProxy.IsoVobSegment(upper, item.lba * blockSize, item.length)
            )
        }

        val collected = HashMap<Int, MutableList<Pair<Int, List<LocalStreamProxy.IsoVobSegment>>>>()
        val ifos = HashMap<Int, List<LocalStreamProxy.IsoVobSegment>>()
        val menuVobs = HashMap<Int, List<LocalStreamProxy.IsoVobSegment>>()
        var vmgIfo = emptyList<LocalStreamProxy.IsoVobSegment>()
        var vmgMenuVob = emptyList<LocalStreamProxy.IsoVobSegment>()
        for ((upper, segs) in byName) {
            val vobMatch = VTS_REGEX.matchEntire(upper)
            val ifoMatch = IFO_REGEX.matchEntire(upper)
            val menuVobMatch = MENU_VOB_REGEX.matchEntire(upper)
            when {
                vobMatch != null -> collected.getOrPut(vobMatch.groupValues[1].toInt()) { mutableListOf() }
                    .add(vobMatch.groupValues[2].toInt() to segs)
                ifoMatch != null -> ifos[ifoMatch.groupValues[1].toInt()] = segs
                menuVobMatch != null -> menuVobs[menuVobMatch.groupValues[1].toInt()] = segs
                upper == "VIDEO_TS.IFO" -> vmgIfo = segs
                upper == "VIDEO_TS.VOB" -> vmgMenuVob = segs
            }
        }
        return LocalStreamProxy.IsoDiscStructure(buildTitleSets(collected), ifos, menuVobs, vmgIfo, vmgMenuVob)
    }

    private fun readIsoDir(lba: Long, length: Long, blockSize: Long): List<IsoDirItem> {
        val off = lba * blockSize
        if (off < 0L || off + length > totalSize) return emptyList()
        val buf = readBytes(off, length.toInt())
        val items = mutableListOf<IsoDirItem>()
        var pos = 0
        val bs = blockSize.toInt()
        while (pos < buf.size) {
            val recLen = u8(buf, pos)
            if (recLen == 0) {
                val next = ((pos / bs) + 1) * bs
                if (next <= pos) break
                pos = next
                continue
            }
            if (pos + recLen > buf.size || recLen < 34) break
            val extentLba = u32le(buf, pos + 2)
            val extentLen = u32le(buf, pos + 10)
            val flags = u8(buf, pos + 25)
            val nameLen = u8(buf, pos + 32)
            if (nameLen > 0 && pos + 33 + nameLen <= buf.size) {
                val raw = String(buf, pos + 33, nameLen, Charsets.ISO_8859_1).substringBefore(';')
                if (raw != "\u0000" && raw != "\u0001") {
                    items.add(IsoDirItem(raw, extentLba, extentLen, (flags and 0x02) != 0))
                }
            }
            pos += recLen
        }
        return items
    }

    private fun buildTitleSets(
        grouped: Map<Int, List<Pair<Int, List<LocalStreamProxy.IsoVobSegment>>>>
    ): List<LocalStreamProxy.IsoTitleSet> {
        return grouped.keys.sorted().mapNotNull { vtsNum ->
            val segs = grouped[vtsNum].orEmpty().sortedBy { it.first }.flatMap { it.second }
            val total = segs.sumOf { it.byteLength }
            if (total > 0L) LocalStreamProxy.IsoTitleSet(vtsNum, segs, total) else null
        }
    }

    private fun readLongAd(data: ByteArray, offset: Int): UdfLongAd {
        val rawLen = u32le(data, offset)
        return UdfLongAd(
            len = rawLen and 0x3FFF_FFFFL,
            extType = ((rawLen ushr 30) and 0x03L).toInt(),
            block = u32le(data, offset + 4),
            partRef = u16le(data, offset + 8)
        )
    }

    private fun u8(data: ByteArray, offset: Int): Int = data[offset].toInt() and 0xFF
    private fun u16le(data: ByteArray, offset: Int): Int = u8(data, offset) or (u8(data, offset + 1) shl 8)
    private fun u32le(data: ByteArray, offset: Int): Long =
        u8(data, offset).toLong() or
            (u8(data, offset + 1).toLong() shl 8) or
            (u8(data, offset + 2).toLong() shl 16) or
            (u8(data, offset + 3).toLong() shl 24)
    private fun u64le(data: ByteArray, offset: Int): Long =
        u32le(data, offset) or (u32le(data, offset + 4) shl 32)

    companion object {
        private const val SECTOR_SIZE = 2048L
        private val VTS_REGEX = Regex("""^VTS_(\d{2})_([1-9]\d*)\.VOB$""", RegexOption.IGNORE_CASE)
        private val IFO_REGEX = Regex("""^VTS_(\d{2})_0\.IFO$""", RegexOption.IGNORE_CASE)
        private val MENU_VOB_REGEX = Regex("""^VTS_(\d{2})_0\.VOB$""", RegexOption.IGNORE_CASE)
    }
}
