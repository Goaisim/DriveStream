package com.drake.drivestream

import java.util.Locale

data class DvdAudioStream(
    val index: Int,
    val languageCode: String?,
    val codeExtension: Int,
    val channels: Int
) {
    val isCommentary: Boolean
        get() = codeExtension == 0x03 || codeExtension == 0x04

    val displayLabel: String
        get() {
            val langName = if (!languageCode.isNullOrBlank()) {
                Locale(languageCode).getDisplayLanguage(Locale.ENGLISH)
                    .replaceFirstChar { if (it.isLowerCase()) it.titlecase(Locale.ENGLISH) else it.toString() }
                    .ifBlank { languageCode.uppercase(Locale.US) }
            } else {
                "Audio ${index + 1}"
            }
            return when (codeExtension) {
                0x02 -> "$langName (Visually Impaired)"
                0x03 -> "$langName (Director's Commentary)"
                0x04 -> "$langName (Alt. Commentary)"
                else -> langName
            }
        }
}

data class DvdCell(
    val index: Int,
    val firstSector: Long,
    val lastSector: Long,
    val durationSeconds: Double
) {
    val vtsByteOffset: Long get() = firstSector * 2048L
    val vtsByteLength: Long get() = if (lastSector >= firstSector) (lastSector - firstSector + 1L) * 2048L else 0L
}

data class DvdChapter(
    val index: Int,
    val startSeconds: Double
) {
    val displayName: String get() = String.format(Locale.US, "Chapter %02d", index + 1)
}

data class DvdPgcItem(
    val vtsNumber: Int,
    val pgcIndex: Int,
    val numPrograms: Int,
    val durationSeconds: Double,
    val cells: List<DvdCell>,
    val chapters: List<DvdChapter>,
    val audioStreams: List<DvdAudioStream>,
    val isPlayAll: Boolean,
    val isExtra: Boolean,
    val totalBytes: Long,
    val episodeNumber: Int? = null
) {
    val id: String get() = "vts$vtsNumber-pgc$pgcIndex"

    val formattedDuration: String
        get() = formatDuration(durationSeconds)

    val formattedSize: String
        get() {
            val mb = totalBytes / (1024.0 * 1024.0)
            return if (mb >= 1024.0) {
                String.format(Locale.US, "%.2f GB", mb / 1024.0)
            } else {
                String.format(Locale.US, "%.1f MB", mb)
            }
        }
}

data class DvdDiscCatalog(
    val fileId: String,
    val primaryVts: Int?,
    val episodes: List<DvdPgcItem>,
    val playAllPgc: DvdPgcItem?,
    val extras: List<DvdPgcItem>
) {
    val isEmpty: Boolean
        get() = episodes.isEmpty() && extras.isEmpty() && playAllPgc == null
}

object DvdIfoParser {
    private const val SECTOR_SIZE = 2048L
    private const val MIN_PGC_SECONDS = 15.0
    private val SIGNATURE = "DVDVIDEO-VTS".toByteArray(Charsets.US_ASCII)

    fun parseVtsIfo(
        vtsNumber: Int,
        data: ByteArray,
        vtsTotalBytes: Long
    ): List<DvdPgcItem> {
        if (data.size < 0x204) return emptyList()
        for (i in SIGNATURE.indices) {
            if (data[i] != SIGNATURE[i]) return emptyList()
        }

        val audioStreams = parseAudioStreams(data)
        val pgciSector = readU32BE(data, 0xCC)
        if (pgciSector <= 0L) return emptyList()
        val pgciOffset = (pgciSector * SECTOR_SIZE).toInt()
        if (pgciOffset < 0 || pgciOffset + 8 > data.size) return emptyList()

        val numPgcs = readU16BE(data, pgciOffset)
        if (numPgcs <= 0 || numPgcs > 512) return emptyList()

        val rawPgcs = mutableListOf<DvdPgcItem>()
        val seenSignatures = HashSet<List<String>>()

        for (i in 0 until numPgcs) {
            val srpOffset = pgciOffset + 8 + (i * 8)
            if (srpOffset + 8 > data.size) break
            val pgcRelOffset = readU32BE(data, srpOffset + 4).toInt()
            val pgcStart = pgciOffset + pgcRelOffset
            if (pgcRelOffset <= 0 || pgcStart + 0xEC > data.size) continue

            val numPrograms = readU8(data, pgcStart + 0x02)
            val numCells = readU8(data, pgcStart + 0x03)
            val durationSec = decodeBcdTime(data, pgcStart + 0x04)
            if (durationSec < MIN_PGC_SECONDS) continue

            val cellInfoOffset = readU16BE(data, pgcStart + 0xE8)
            if (cellInfoOffset <= 0 || numCells <= 0) continue
            val cellTableStart = pgcStart + cellInfoOffset

            val cells = mutableListOf<DvdCell>()
            var totalBytes = 0L
            val cellStartTimes = mutableListOf<Double>()
            var runningSec = 0.0

            for (c in 0 until numCells) {
                val cOff = cellTableStart + (c * 24)
                if (cOff + 24 > data.size) break
                val cellDur = decodeBcdTime(data, cOff + 0x04)
                val firstSector = readU32BE(data, cOff + 0x08)
                val lastSector = readU32BE(data, cOff + 0x14)
                if (lastSector < firstSector) continue

                val rawByteStart = firstSector * SECTOR_SIZE
                val rawByteEnd = minOf((lastSector + 1L) * SECTOR_SIZE, vtsTotalBytes)
                if (rawByteEnd <= rawByteStart) continue

                val clampedLast = maxOf(firstSector, (rawByteEnd - 1L) / SECTOR_SIZE)
                cellStartTimes.add(runningSec)
                runningSec += maxOf(cellDur, 0.0)
                totalBytes += (rawByteEnd - rawByteStart)
                cells.add(DvdCell(c, firstSector, clampedLast, cellDur))
            }

            if (cells.isEmpty() || totalBytes <= 0L) continue

            val sig = cells.map { "${it.firstSector}-${it.lastSector}" }
            if (!seenSignatures.add(sig)) continue

            val effectiveDuration = if (durationSec > 0.0) durationSec else runningSec
            val chapters = parseChapters(data, pgcStart, numPrograms, cellStartTimes)

            rawPgcs.add(
                DvdPgcItem(
                    vtsNumber = vtsNumber,
                    pgcIndex = i,
                    numPrograms = maxOf(numPrograms, chapters.size),
                    durationSeconds = effectiveDuration,
                    cells = cells,
                    chapters = chapters,
                    audioStreams = audioStreams,
                    isPlayAll = false,
                    isExtra = false,
                    totalBytes = totalBytes
                )
            )
        }

        return markPlayAllPgcs(rawPgcs)
    }

    fun buildDiscCatalog(fileId: String, pgcsByVts: Map<Int, List<DvdPgcItem>>): DvdDiscCatalog {
        val nonEmpty = pgcsByVts.filterValues { it.isNotEmpty() }
        if (nonEmpty.isEmpty()) {
            return DvdDiscCatalog(fileId, null, emptyList(), null, emptyList())
        }

        val primaryVts = nonEmpty.keys.maxWithOrNull { a, b ->
            val aList = nonEmpty[a].orEmpty().filterNot { it.isPlayAll }
            val bList = nonEmpty[b].orEmpty().filterNot { it.isPlayAll }
            val aEpCount = aList.count { it.durationSeconds in 900.0..3900.0 }
            val bEpCount = bList.count { it.durationSeconds in 900.0..3900.0 }
            if (aEpCount != bEpCount) {
                aEpCount.compareTo(bEpCount)
            } else {
                val aDur = aList.sumOf { it.durationSeconds }
                val bDur = bList.sumOf { it.durationSeconds }
                val cmpDur = aDur.compareTo(bDur)
                if (cmpDur != 0) cmpDur else b.compareTo(a)
            }
        }

        val episodes = mutableListOf<DvdPgcItem>()
        var playAllPgc: DvdPgcItem? = null
        val extras = mutableListOf<DvdPgcItem>()

        if (primaryVts != null) {
            val primaryItems = nonEmpty[primaryVts].orEmpty()
            val candidates = primaryItems.filterNot { it.isPlayAll }
            playAllPgc = primaryItems.filter { it.isPlayAll }.maxByOrNull { it.durationSeconds }
            val med = median(candidates.map { it.durationSeconds })
            val minEpisodeCutoff = if (candidates.size >= 2 && med >= 900.0) maxOf(300.0, med * 0.35) else 0.0

            var epCounter = 1
            for (item in candidates.sortedBy { it.pgcIndex }) {
                if (minEpisodeCutoff > 0.0 && item.durationSeconds < minEpisodeCutoff) {
                    extras.add(item.copy(isExtra = true, episodeNumber = null))
                } else {
                    episodes.add(item.copy(isExtra = false, episodeNumber = epCounter))
                    epCounter += 1
                }
            }
        }

        for (vtsNum in nonEmpty.keys.sorted()) {
            if (vtsNum == primaryVts) continue
            for (item in nonEmpty[vtsNum].orEmpty().filterNot { it.isPlayAll }.sortedBy { it.pgcIndex }) {
                extras.add(item.copy(isExtra = true, episodeNumber = null))
            }
        }

        return DvdDiscCatalog(fileId, primaryVts, episodes, playAllPgc, extras)
    }

    private fun markPlayAllPgcs(items: List<DvdPgcItem>): List<DvdPgcItem> {
        if (items.size < 2) return items
        val med = median(items.map { it.durationSeconds })

        return items.mapIndexed { idx, candidate ->
            var coveredOthers = 0
            for (otherIdx in items.indices) {
                if (otherIdx == idx) continue
                val other = items[otherIdx]
                if (other.durationSeconds < candidate.durationSeconds &&
                    coversAllCells(candidate.cells, other.cells)
                ) {
                    coveredOthers += 1
                }
            }
            val byUnion = coveredOthers >= 2
            val byDuration = items.size >= 3 && med >= 600.0 && candidate.durationSeconds > med * 1.8
            if (byUnion || byDuration) candidate.copy(isPlayAll = true) else candidate
        }
    }

    private fun coversAllCells(container: List<DvdCell>, subset: List<DvdCell>): Boolean {
        if (subset.isEmpty()) return false
        val merged = mergeSectorRanges(container)
        return subset.all { cell -> merged.any { cell.firstSector >= it.first && cell.lastSector <= it.second } }
    }

    private fun mergeSectorRanges(cells: List<DvdCell>): List<Pair<Long, Long>> {
        val sorted = cells.map { it.firstSector to it.lastSector }.sortedBy { it.first }
        val out = mutableListOf<Pair<Long, Long>>()
        for (range in sorted) {
            val last = out.lastOrNull()
            if (last != null && range.first <= last.second + 1L) {
                out[out.lastIndex] = last.first to maxOf(last.second, range.second)
            } else {
                out.add(range)
            }
        }
        return out
    }

    private fun median(values: List<Double>): Double {
        if (values.isEmpty()) return 0.0
        val sorted = values.sorted()
        val mid = sorted.size / 2
        return if (sorted.size % 2 == 0) (sorted[mid - 1] + sorted[mid]) / 2.0 else sorted[mid]
    }

    private fun parseAudioStreams(data: ByteArray): List<DvdAudioStream> {
        if (data.size < 0x204) return emptyList()
        val count = minOf(readU16BE(data, 0x202), 8)
        if (count <= 0) return emptyList()
        return buildList {
            for (i in 0 until count) {
                val off = 0x204 + (i * 8)
                if (off + 8 > data.size) break
                val channels = (readU8(data, off + 1) and 0x07) + 1
                val b2 = readU8(data, off + 2)
                val b3 = readU8(data, off + 3)
                val lang = if (b2 in 0x20..0x7E && b3 in 0x20..0x7E) {
                    String(byteArrayOf(b2.toByte(), b3.toByte()), Charsets.US_ASCII).lowercase(Locale.US)
                } else {
                    null
                }
                val codeExt = readU8(data, off + 5)
                add(DvdAudioStream(i, lang, codeExt, channels))
            }
        }
    }

    private fun parseChapters(
        data: ByteArray,
        pgcStart: Int,
        numPrograms: Int,
        cellStartTimes: List<Double>
    ): List<DvdChapter> {
        if (numPrograms <= 0 || cellStartTimes.isEmpty()) return emptyList()
        val pmapRel = readU16BE(data, pgcStart + 0xE6)
        if (pmapRel <= 0) {
            return (0 until minOf(numPrograms, cellStartTimes.size)).map { idx ->
                DvdChapter(idx, cellStartTimes[idx])
            }
        }
        val pmapStart = pgcStart + pmapRel
        return buildList {
            for (p in 0 until numPrograms) {
                if (pmapStart + p >= data.size) break
                val entryCellIdx = readU8(data, pmapStart + p) - 1
                val startSec = cellStartTimes.getOrNull(entryCellIdx) ?: 0.0
                add(DvdChapter(p, startSec))
            }
        }
    }

    private fun decodeBcd(byteVal: Int): Int = ((byteVal ushr 4) * 10) + (byteVal and 0x0F)

    private fun decodeBcdTime(data: ByteArray, offset: Int): Double {
        if (offset + 4 > data.size) return 0.0
        val hh = decodeBcd(readU8(data, offset))
        val mm = decodeBcd(readU8(data, offset + 1))
        val ss = decodeBcd(readU8(data, offset + 2))
        val frameByte = readU8(data, offset + 3)
        val fpsFlag = (frameByte ushr 6) and 0x03
        val fps = when (fpsFlag) {
            3 -> 29.97
            1 -> 25.0
            else -> 30.0
        }
        val frames = decodeBcd(frameByte and 0x3F)
        val frac = minOf(frames / fps, 0.999)
        return (hh * 3600 + mm * 60 + ss) + frac
    }

    private fun readU8(data: ByteArray, offset: Int): Int = data[offset].toInt() and 0xFF

    private fun readU16BE(data: ByteArray, offset: Int): Int =
        (readU8(data, offset) shl 8) or readU8(data, offset + 1)

    private fun readU32BE(data: ByteArray, offset: Int): Long =
        (readU8(data, offset).toLong() shl 24) or
            (readU8(data, offset + 1).toLong() shl 16) or
            (readU8(data, offset + 2).toLong() shl 8) or
            readU8(data, offset + 3).toLong()
}
