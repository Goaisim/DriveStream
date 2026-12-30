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

sealed class DvdMenuAction {
    data class LinkMenuPgc(val pgcIndex: Int) : DvdMenuAction()
    data class JumpVtsTitle(val titleNumber: Int) : DvdMenuAction()
    data class JumpGlobalTitle(val titleNumber: Int) : DvdMenuAction()
    data class JumpRootMenu(val vtsNumber: Int?) : DvdMenuAction()
    data class LinkCell(val cellNumber: Int) : DvdMenuAction()
    data class Unknown(val hex: String) : DvdMenuAction()
}

data class DvdMenuButton(
    val index: Int,
    val x1: Int,
    val y1: Int,
    val x2: Int,
    val y2: Int,
    val frameWidth: Int,
    val frameHeight: Int,
    val up: Int,
    val down: Int,
    val left: Int,
    val right: Int,
    val action: DvdMenuAction
) {
    val normX: Float get() = x1.toFloat() / maxOf(frameWidth, 1).toFloat()
    val normY: Float get() = y1.toFloat() / maxOf(frameHeight, 1).toFloat()
    val normW: Float get() = maxOf(x2 - x1, 1).toFloat() / maxOf(frameWidth, 1).toFloat()
    val normH: Float get() = maxOf(y2 - y1, 1).toFloat() / maxOf(frameHeight, 1).toFloat()
}

data class DvdMenuPgc(
    val vtsNumber: Int,
    val menuPgcIndex: Int,
    val entryId: Int,
    val durationSeconds: Double,
    val frameHeight: Int,
    val cells: List<DvdCell>,
    val totalBytes: Long,
    val buttons: List<DvdMenuButton> = emptyList()
) {
    val id: String get() = "menu-$vtsNumber-$menuPgcIndex"
    val menuType: Int get() = entryId and 0x0F
    val isStartCandidate: Boolean get() = menuType == 0x02 || menuType == 0x03

    val roleLabel: String
        get() = when (menuType) {
            0x02 -> "Title Menu"
            0x03 -> "Root Menu"
            0x04 -> "Subtitles Menu"
            0x05 -> "Audio Menu"
            0x06 -> "Angle Menu"
            0x07 -> "Chapters Menu"
            else -> if (vtsNumber == 0) "VMG Menu ${menuPgcIndex + 1}" else "Menu ${menuPgcIndex + 1}"
        }

    val formattedDuration: String get() = formatDuration(durationSeconds)
}

data class DvdTitlePointer(
    val globalTitle: Int,
    val vtsNumber: Int,
    val vtsTitleNumber: Int
)

data class DvdDiscMenus(
    val menus: List<DvdMenuPgc>,
    val titleTable: List<DvdTitlePointer>,
    val startMenu: DvdMenuPgc?
) {
    val isEmpty: Boolean get() = menus.isEmpty()
}

object DvdIfoParser {
    private const val SECTOR_SIZE = 2048L
    private const val MIN_PGC_SECONDS = 15.0
    private val SIGNATURE = "DVDVIDEO-VTS".toByteArray(Charsets.US_ASCII)
    private val VMG_SIGNATURE = "DVDVIDEO-VMG".toByteArray(Charsets.US_ASCII)

    fun parseVmgTitleTable(data: ByteArray): List<DvdTitlePointer> {
        if (data.size < 0xC8) return emptyList()
        for (i in VMG_SIGNATURE.indices) {
            if (data[i] != VMG_SIGNATURE[i]) return emptyList()
        }
        val srptSector = readU32BE(data, 0xC4)
        if (srptSector <= 0L) return emptyList()
        val off = (srptSector * SECTOR_SIZE).toInt()
        if (off < 0 || off + 8 > data.size) return emptyList()
        val numTitles = minOf(readU16BE(data, off), 99)
        return buildList {
            for (i in 0 until numTitles) {
                val entryOff = off + 8 + (i * 12)
                if (entryOff + 12 > data.size) break
                val vtsNum = readU8(data, entryOff + 6)
                val vtsTitleNum = readU8(data, entryOff + 7)
                if (vtsNum > 0 && vtsTitleNum > 0) {
                    add(DvdTitlePointer(i + 1, vtsNum, vtsTitleNum))
                }
            }
        }
    }

    fun parseMenuPgciUt(
        vtsNumber: Int,
        data: ByteArray,
        menuVobTotalBytes: Long
    ): List<DvdMenuPgc> {
        if (data.size < 0x102 || menuVobTotalBytes <= 0L) return emptyList()
        val expected = if (vtsNumber == 0) VMG_SIGNATURE else SIGNATURE
        for (i in expected.indices) {
            if (data[i] != expected[i]) return emptyList()
        }

        val ptrOffset = if (vtsNumber == 0) 0xC8 else 0xD0
        val utSector = readU32BE(data, ptrOffset)
        if (utSector <= 0L) return emptyList()
        val utOffset = (utSector * SECTOR_SIZE).toInt()
        if (utOffset < 0 || utOffset + 8 > data.size) return emptyList()

        val vAtr = readU16BE(data, 0x100)
        val frameHeight = if (((vAtr ushr 12) and 0x03) == 1) 576 else 480

        val numLUs = readU16BE(data, utOffset)
        if (numLUs <= 0 || numLUs > 32) return emptyList()

        var chosenLuOffset: Int? = null
        for (i in 0 until numLUs) {
            val luEntry = utOffset + 8 + (i * 8)
            if (luEntry + 8 > data.size) break
            val b0 = readU8(data, luEntry)
            val b1 = readU8(data, luEntry + 1)
            val relOff = readU32BE(data, luEntry + 4).toInt()
            val absOff = utOffset + relOff
            if (relOff <= 0 || absOff + 8 > data.size) continue
            if (chosenLuOffset == null) chosenLuOffset = absOff
            if (b0 == 0x65 && b1 == 0x6E) {
                chosenLuOffset = absOff
                break
            }
        }
        val luOffset = chosenLuOffset ?: return emptyList()

        val numPgcs = minOf(readU16BE(data, luOffset), 256)
        if (numPgcs <= 0) return emptyList()

        val result = mutableListOf<DvdMenuPgc>()
        for (i in 0 until numPgcs) {
            val srpOff = luOffset + 8 + (i * 8)
            if (srpOff + 8 > data.size) break
            val entryId = readU8(data, srpOff)
            val pgcRel = readU32BE(data, srpOff + 4).toInt()
            val pgcStart = luOffset + pgcRel
            if (pgcRel <= 0 || pgcStart + 0xEC > data.size) continue

            val numCells = readU8(data, pgcStart + 0x03)
            val durationSec = decodeBcdTime(data, pgcStart + 0x04)
            val cellInfoOffset = readU16BE(data, pgcStart + 0xE8)
            if (cellInfoOffset <= 0 || numCells <= 0) continue

            val cellTableStart = pgcStart + cellInfoOffset
            val cells = mutableListOf<DvdCell>()
            var totalBytes = 0L
            var runningSec = 0.0

            for (c in 0 until numCells) {
                val cOff = cellTableStart + (c * 24)
                if (cOff + 24 > data.size) break
                val cellDur = decodeBcdTime(data, cOff + 0x04)
                val firstSector = readU32BE(data, cOff + 0x08)
                val lastSector = readU32BE(data, cOff + 0x14)
                if (lastSector < firstSector) continue

                val rawByteStart = firstSector * SECTOR_SIZE
                val rawByteEnd = minOf((lastSector + 1L) * SECTOR_SIZE, menuVobTotalBytes)
                if (rawByteEnd <= rawByteStart) continue

                val clampedLast = maxOf(firstSector, (rawByteEnd - 1L) / SECTOR_SIZE)
                runningSec += maxOf(cellDur, 0.0)
                totalBytes += rawByteEnd - rawByteStart
                cells.add(DvdCell(c, firstSector, clampedLast, cellDur))
            }

            if (cells.isEmpty() || totalBytes <= 0L) continue
            result.add(
                DvdMenuPgc(
                    vtsNumber = vtsNumber,
                    menuPgcIndex = i,
                    entryId = entryId,
                    durationSeconds = if (durationSec > 0.0) durationSec else runningSec,
                    frameHeight = frameHeight,
                    cells = cells,
                    totalBytes = totalBytes
                )
            )
        }
        return result
    }

    fun parsePciButtons(vobSample: ByteArray, defaultFrameHeight: Int = 480): List<DvdMenuButton> {
        val packLen = 2048
        val totalPacks = vobSample.size / packLen
        for (p in 0 until totalPacks) {
            val base = p * packLen
            val packEnd = base + packLen
            if (base + 0x2D > vobSample.size) break
            if (readU8(vobSample, base) != 0x00 ||
                readU8(vobSample, base + 1) != 0x00 ||
                readU8(vobSample, base + 2) != 0x01 ||
                readU8(vobSample, base + 3) != 0xBA
            ) continue

            var pos = base + 14 + (readU8(vobSample, base + 13) and 0x07)
            if (pos + 6 <= packEnd &&
                readU8(vobSample, pos) == 0x00 &&
                readU8(vobSample, pos + 1) == 0x00 &&
                readU8(vobSample, pos + 2) == 0x01 &&
                readU8(vobSample, pos + 3) == 0xBB
            ) {
                pos += 6 + readU16BE(vobSample, pos + 4)
            }

            if (pos + 7 > packEnd ||
                readU8(vobSample, pos) != 0x00 ||
                readU8(vobSample, pos + 1) != 0x00 ||
                readU8(vobSample, pos + 2) != 0x01 ||
                readU8(vobSample, pos + 3) != 0xBF ||
                readU8(vobSample, pos + 6) != 0x00
            ) continue

            val pciBase = pos + 7
            if (pciBase + 0x8E > packEnd) continue
            val hliSs = readU16BE(vobSample, pciBase + 0x60) and 0x03
            if (hliSs == 0) continue

            val btnOfn = readU8(vobSample, pciBase + 0x70)
            val btnNs = minOf(readU8(vobSample, pciBase + 0x71) and 0x3F, 36)
            if (btnNs == 0) continue

            val buttons = mutableListOf<DvdMenuButton>()
            for (i in 0 until btnNs) {
                val bo = pciBase + 0x8E + (i * 18)
                if (bo + 18 > packEnd) break

                val b0 = readU8(vobSample, bo)
                val b1 = readU8(vobSample, bo + 1)
                val b2 = readU8(vobSample, bo + 2)
                val b3 = readU8(vobSample, bo + 3)
                val b4 = readU8(vobSample, bo + 4)
                val b5 = readU8(vobSample, bo + 5)

                val x1 = ((b0 and 0x3F) shl 4) or (b1 ushr 4)
                val x2 = ((b1 and 0x03) shl 8) or b2
                val y1 = ((b3 and 0x3F) shl 4) or (b4 ushr 4)
                val y2 = ((b4 and 0x03) shl 8) or b5
                if (x2 <= x1 || y2 <= y1 || x2 > 720 || y2 > 600) continue

                val frameH = maxOf(defaultFrameHeight, if (y2 > 480) 576 else 480)
                val up = readU8(vobSample, bo + 6) and 0x3F
                val down = readU8(vobSample, bo + 7) and 0x3F
                val left = readU8(vobSample, bo + 8) and 0x3F
                val right = readU8(vobSample, bo + 9) and 0x3F
                val cmd = IntArray(8) { readU8(vobSample, bo + 10 + it) }
                buttons.add(
                    DvdMenuButton(
                        index = btnOfn + i + 1,
                        x1 = x1,
                        y1 = y1,
                        x2 = x2,
                        y2 = y2,
                        frameWidth = 720,
                        frameHeight = frameH,
                        up = up,
                        down = down,
                        left = left,
                        right = right,
                        action = decodeVmCommand(cmd)
                    )
                )
            }
            if (buttons.isNotEmpty()) return buttons
        }
        return emptyList()
    }

    fun decodeVmCommand(bytes: IntArray): DvdMenuAction {
        if (bytes.size != 8) return DvdMenuAction.Unknown("")
        val b0 = bytes[0]
        val b1 = bytes[1]
        when {
            b0 == 0x20 && b1 == 0x04 -> {
                val pgcn = (bytes[6] shl 8) or bytes[7]
                if (pgcn > 0) return DvdMenuAction.LinkMenuPgc(pgcn - 1)
            }
            b0 == 0x20 && b1 == 0x07 -> {
                val cn = bytes[7]
                if (cn > 0) return DvdMenuAction.LinkCell(cn)
            }
            b0 == 0x30 && b1 == 0x02 -> {
                val tt = bytes[5]
                if (tt > 0) return DvdMenuAction.JumpGlobalTitle(tt)
            }
            b0 == 0x30 && b1 == 0x03 -> {
                val tt = bytes[5]
                if (tt > 0) return DvdMenuAction.JumpVtsTitle(tt)
            }
            b0 == 0x30 && b1 == 0x06 -> {
                val vts = bytes[4]
                return DvdMenuAction.JumpRootMenu(if (vts > 0) vts else null)
            }
            b0 == 0x30 && b1 == 0x08 -> {
                return DvdMenuAction.JumpRootMenu(null)
            }
        }
        return DvdMenuAction.Unknown(bytes.joinToString(" ") { String.format(Locale.US, "%02X", it) })
    }

    fun pickStartMenu(menus: List<DvdMenuPgc>, primaryVts: Int?): DvdMenuPgc? {
        val withButtons = menus.filter { it.buttons.isNotEmpty() && it.durationSeconds >= 1.0 }
        if (primaryVts != null) {
            withButtons.firstOrNull { it.vtsNumber == primaryVts && it.menuType == 0x03 }?.let { return it }
        }
        withButtons.firstOrNull { it.isStartCandidate }?.let { return it }
        withButtons.firstOrNull()?.let { return it }
        if (primaryVts != null) {
            menus.firstOrNull { it.vtsNumber == primaryVts && it.menuType == 0x03 && it.durationSeconds >= 1.0 }?.let { return it }
        }
        menus.firstOrNull { it.isStartCandidate && it.durationSeconds >= 1.0 }?.let { return it }
        return menus.firstOrNull { it.durationSeconds >= 1.0 } ?: menus.firstOrNull()
    }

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
