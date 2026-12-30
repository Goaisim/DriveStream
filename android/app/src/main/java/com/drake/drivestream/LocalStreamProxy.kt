package com.drake.drivestream

import android.content.Context
import android.net.Uri
import android.webkit.CookieManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.runBlocking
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
        .readTimeout(0, TimeUnit.SECONDS)
        .followRedirects(true)
        .followSslRedirects(true)
        .retryOnConnectionFailure(true)
        .build()

    private val serverLock = Any()
    private val connCounter = AtomicLong(0L)
    private val hlsCounter = AtomicLong(0L)

    // 1 MB aligned LRU block cache (max 48 MB total) for fast DVD ISO random-access reads
    private val cacheLock = Object()
    private var activeCacheFileId: String? = null
    private var cachedBytes: Long = 0L
    private val blockCache = LinkedHashMap<String, ByteArray>(64, 0.75f, true)
    private val inFlightBlocks = HashSet<String>()
    private val fileSizes = HashMap<String, Long>()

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

    fun clearCache() {
        synchronized(cacheLock) {
            blockCache.clear()
            cachedBytes = 0L
            activeCacheFileId = null
            cacheLock.notifyAll()
        }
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
                Thread({ handleConnection(clientConn) }, "DriveProxy-Conn-$id").apply {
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

    private fun handleConnection(clientConn: Socket) {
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
                    handleHlsProxy(socket, method, rawTarget, headers)
                    return
                }

                val target = extractStreamTarget(rawTarget)
                if (target == null) {
                    writeSimpleResponse(socket.getOutputStream(), 400, "Bad Request")
                    return
                }

                handleDriveStream(socket, method, target, headers["range"])
            } catch (_: IOException) {
                // Client (LibVLC) frequently closes a range socket early when probing headers/IFOs.
            } catch (e: Exception) {
                _lastProxyStatus.value = "Proxy :$PORT -> Error: ${e.message ?: e.javaClass.simpleName}"
            }
        }
    }

    private fun handleDriveStream(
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
            client.newCall(req).execute().use { response ->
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

        client.newCall(reqBuilder.build()).execute().use { response ->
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
