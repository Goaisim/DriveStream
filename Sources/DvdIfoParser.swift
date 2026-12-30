import Foundation

struct DvdAudioStream: Identifiable, Hashable {
    let index: Int
    let languageCode: String?
    let codeExtension: UInt8
    let channels: Int

    var id: Int { index }

    var isCommentary: Bool {
        codeExtension == 0x03 || codeExtension == 0x04
    }

    var displayLabel: String {
        let langName: String
        if let code = languageCode, !code.isEmpty {
            langName = Locale(identifier: "en").localizedString(forLanguageCode: code)?.capitalized ?? code.uppercased()
        } else {
            langName = "Audio \(index + 1)"
        }
        switch codeExtension {
        case 0x02: return "\(langName) (Visually Impaired)"
        case 0x03: return "\(langName) (Director's Commentary)"
        case 0x04: return "\(langName) (Alt. Commentary)"
        default: return langName
        }
    }
}

struct DvdCell: Hashable {
    let index: Int
    let firstSector: UInt32
    let lastSector: UInt32
    let durationSeconds: Double

    var vtsByteOffset: Int64 { Int64(firstSector) * 2048 }
    var vtsByteLength: Int64 {
        guard lastSector >= firstSector else { return 0 }
        return (Int64(lastSector) - Int64(firstSector) + 1) * 2048
    }
}

struct DvdChapter: Identifiable, Hashable {
    let index: Int
    let startSeconds: Double

    var id: Int { index }
    var displayName: String { String(format: "Chapter %02d", index + 1) }
}

struct DvdPgcItem: Identifiable, Hashable {
    let vtsNumber: Int
    let pgcIndex: Int
    let numPrograms: Int
    let durationSeconds: Double
    let cells: [DvdCell]
    let chapters: [DvdChapter]
    let audioStreams: [DvdAudioStream]
    let isPlayAll: Bool
    let isExtra: Bool
    let totalBytes: Int64
    var episodeNumber: Int? = nil

    var id: String { "vts\(vtsNumber)-pgc\(pgcIndex)" }

    var formattedDuration: String {
        let total = max(Int(durationSeconds.rounded()), 0)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    var cellSignature: [String] {
        cells.map { "\($0.firstSector)-\($0.lastSector)" }
    }
}

struct DvdDiscCatalog: Hashable {
    let fileId: String
    let primaryVts: Int?
    let episodes: [DvdPgcItem]
    let playAllPgc: DvdPgcItem?
    let extras: [DvdPgcItem]

    var isEmpty: Bool {
        episodes.isEmpty && extras.isEmpty && playAllPgc == nil
    }
}

enum DvdMenuAction: Hashable {
    case linkMenuPgc(pgcIndex: Int)
    case jumpVtsTitle(titleNumber: Int)
    case jumpGlobalTitle(titleNumber: Int)
    case jumpRootMenu(vtsNumber: Int?)
    case linkCell(cellNumber: Int)
    case unknown(hex: String)
}

struct DvdMenuButton: Identifiable, Hashable {
    let index: Int
    let x1: Int
    let y1: Int
    let x2: Int
    let y2: Int
    let frameWidth: Int
    let frameHeight: Int
    let up: Int
    let down: Int
    let left: Int
    let right: Int
    let action: DvdMenuAction

    var id: Int { index }

    var normX: Double { Double(x1) / Double(max(frameWidth, 1)) }
    var normY: Double { Double(y1) / Double(max(frameHeight, 1)) }
    var normW: Double { Double(max(x2 - x1, 1)) / Double(max(frameWidth, 1)) }
    var normH: Double { Double(max(y2 - y1, 1)) / Double(max(frameHeight, 1)) }
}

struct DvdMenuPgc: Identifiable, Hashable {
    let vtsNumber: Int
    let menuPgcIndex: Int
    let entryId: UInt8
    let durationSeconds: Double
    let frameHeight: Int
    let cells: [DvdCell]
    let totalBytes: Int64
    var buttons: [DvdMenuButton] = []

    var id: String { "menu-\(vtsNumber)-\(menuPgcIndex)" }
    var menuType: UInt8 { entryId & 0x0F }
    var isStartCandidate: Bool { menuType == 0x02 || menuType == 0x03 }

    var roleLabel: String {
        switch menuType {
        case 0x02: return "Title Menu"
        case 0x03: return "Root Menu"
        case 0x04: return "Subtitles Menu"
        case 0x05: return "Audio Menu"
        case 0x06: return "Angle Menu"
        case 0x07: return "Chapters Menu"
        default: return vtsNumber == 0 ? "VMG Menu \(menuPgcIndex + 1)" : "Menu \(menuPgcIndex + 1)"
        }
    }

    var formattedDuration: String {
        let total = max(Int(durationSeconds.rounded()), 0)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct DvdTitlePointer: Hashable {
    let globalTitle: Int
    let vtsNumber: Int
    let vtsTitleNumber: Int
}

struct DvdDiscMenus: Hashable {
    let menus: [DvdMenuPgc]
    let titleTable: [DvdTitlePointer]
    let startMenu: DvdMenuPgc?

    var isEmpty: Bool { menus.isEmpty }
}

enum DvdIfoParser {
    private static let sectorSize: Int64 = 2048
    private static let minPgcSeconds: Double = 15.0
    private static let signature = Data("DVDVIDEO-VTS".utf8)
    private static let vmgSignature = Data("DVDVIDEO-VMG".utf8)

    static func parseVmgTitleTable(data: Data) -> [DvdTitlePointer] {
        guard data.count >= 0xC8,
              data.subdata(in: data.startIndex..<(data.startIndex + 12)) == vmgSignature else {
            return []
        }
        let srptSector = readU32BE(data, 0xC4)
        guard srptSector > 0 else { return [] }
        let off = Int(Int64(srptSector) * sectorSize)
        guard off + 8 <= data.count else { return [] }
        let numTitles = min(Int(readU16BE(data, off)), 99)
        var out: [DvdTitlePointer] = []
        for i in 0..<numTitles {
            let entryOff = off + 8 + (i * 12)
            guard entryOff + 12 <= data.count else { break }
            let vtsNum = Int(readU8(data, entryOff + 6))
            let vtsTitleNum = Int(readU8(data, entryOff + 7))
            if vtsNum > 0 && vtsTitleNum > 0 {
                out.append(DvdTitlePointer(globalTitle: i + 1, vtsNumber: vtsNum, vtsTitleNumber: vtsTitleNum))
            }
        }
        return out
    }

    static func parseMenuPgciUt(
        vtsNumber: Int,
        data: Data,
        menuVobTotalBytes: Int64
    ) -> [DvdMenuPgc] {
        guard data.count >= 0x102, menuVobTotalBytes > 0 else { return [] }
        let expectedSig = vtsNumber == 0 ? vmgSignature : signature
        guard data.subdata(in: data.startIndex..<(data.startIndex + 12)) == expectedSig else {
            return []
        }

        let ptrOffset = vtsNumber == 0 ? 0xC8 : 0xD0
        let utSector = readU32BE(data, ptrOffset)
        guard utSector > 0 else { return [] }
        let utOffset = Int(Int64(utSector) * sectorSize)
        guard utOffset + 8 <= data.count else { return [] }

        let vAtr = readU16BE(data, 0x100)
        let frameHeight = (((vAtr >> 12) & 0x03) == 1) ? 576 : 480

        let numLUs = Int(readU16BE(data, utOffset))
        guard numLUs > 0, numLUs <= 32 else { return [] }

        var chosenLuOffset: Int?
        for i in 0..<numLUs {
            let luEntry = utOffset + 8 + (i * 8)
            guard luEntry + 8 <= data.count else { break }
            let b0 = readU8(data, luEntry)
            let b1 = readU8(data, luEntry + 1)
            let relOff = Int(readU32BE(data, luEntry + 4))
            let absOff = utOffset + relOff
            guard relOff > 0, absOff + 8 <= data.count else { continue }
            if chosenLuOffset == nil {
                chosenLuOffset = absOff
            }
            if b0 == 0x65 && b1 == 0x6E { // "en"
                chosenLuOffset = absOff
                break
            }
        }
        guard let luOffset = chosenLuOffset else { return [] }

        let numPgcs = min(Int(readU16BE(data, luOffset)), 256)
        guard numPgcs > 0 else { return [] }

        var result: [DvdMenuPgc] = []
        for i in 0..<numPgcs {
            let srpOff = luOffset + 8 + (i * 8)
            guard srpOff + 8 <= data.count else { break }
            let entryId = readU8(data, srpOff)
            let pgcRel = Int(readU32BE(data, srpOff + 4))
            let pgcStart = luOffset + pgcRel
            guard pgcRel > 0, pgcStart + 0xEC <= data.count else { continue }

            let numCells = Int(readU8(data, pgcStart + 0x03))
            let durationSec = decodeBcdTime(data, offset: pgcStart + 0x04)
            let cellInfoOffset = Int(readU16BE(data, pgcStart + 0xE8))
            guard cellInfoOffset > 0, numCells > 0 else { continue }

            let cellTableStart = pgcStart + cellInfoOffset
            var cells: [DvdCell] = []
            var totalBytes: Int64 = 0
            var runningSec: Double = 0

            for c in 0..<numCells {
                let cOff = cellTableStart + (c * 24)
                guard cOff + 24 <= data.count else { break }
                let cellDur = decodeBcdTime(data, offset: cOff + 0x04)
                let firstSector = readU32BE(data, cOff + 0x08)
                let lastSector = readU32BE(data, cOff + 0x14)
                guard lastSector >= firstSector else { continue }

                let rawByteStart = Int64(firstSector) * sectorSize
                let rawByteEnd = min((Int64(lastSector) + 1) * sectorSize, menuVobTotalBytes)
                guard rawByteEnd > rawByteStart else { continue }

                let clampedLast = UInt32(max(Int64(firstSector), (rawByteEnd - 1) / sectorSize))
                runningSec += max(cellDur, 0)
                totalBytes += rawByteEnd - rawByteStart
                cells.append(DvdCell(
                    index: c,
                    firstSector: firstSector,
                    lastSector: clampedLast,
                    durationSeconds: cellDur
                ))
            }

            guard !cells.isEmpty, totalBytes > 0 else { continue }
            result.append(DvdMenuPgc(
                vtsNumber: vtsNumber,
                menuPgcIndex: i,
                entryId: entryId,
                durationSeconds: durationSec > 0 ? durationSec : runningSec,
                frameHeight: frameHeight,
                cells: cells,
                totalBytes: totalBytes
            ))
        }
        return result
    }

    static func parsePciButtons(in vobSample: Data, defaultFrameHeight: Int = 480) -> [DvdMenuButton] {
        let packLen = 2048
        let totalPacks = vobSample.count / packLen
        guard totalPacks > 0 else { return [] }

        for p in 0..<totalPacks {
            let base = p * packLen
            guard base + 0x2D <= vobSample.count,
                  readU8(vobSample, base) == 0x00,
                  readU8(vobSample, base + 1) == 0x00,
                  readU8(vobSample, base + 2) == 0x01,
                  readU8(vobSample, base + 3) == 0xBA else {
                continue
            }

            var pos = base + 14 + Int(readU8(vobSample, base + 13) & 0x07)
            if pos + 6 <= base + packLen,
               readU8(vobSample, pos) == 0x00,
               readU8(vobSample, pos + 1) == 0x00,
               readU8(vobSample, pos + 2) == 0x01,
               readU8(vobSample, pos + 3) == 0xBB {
                let sysLen = Int(readU16BE(vobSample, pos + 4))
                pos += 6 + sysLen
            }

            guard pos + 7 <= base + packLen,
                  readU8(vobSample, pos) == 0x00,
                  readU8(vobSample, pos + 1) == 0x00,
                  readU8(vobSample, pos + 2) == 0x01,
                  readU8(vobSample, pos + 3) == 0xBF,
                  readU8(vobSample, pos + 6) == 0x00 else {
                continue
            }

            let pciBase = pos + 7
            guard pciBase + 0x8E <= base + packLen else { continue }
            let hliSs = readU16BE(vobSample, pciBase + 0x60) & 0x03
            guard hliSs != 0 else { continue }

            let btnOfn = Int(readU8(vobSample, pciBase + 0x70))
            let btnNs = min(Int(readU8(vobSample, pciBase + 0x71) & 0x3F), 36)
            guard btnNs > 0 else { continue }

            var buttons: [DvdMenuButton] = []
            for i in 0..<btnNs {
                let bo = pciBase + 0x8E + (i * 18)
                guard bo + 18 <= base + packLen else { break }

                let b0 = Int(readU8(vobSample, bo))
                let b1 = Int(readU8(vobSample, bo + 1))
                let b2 = Int(readU8(vobSample, bo + 2))
                let b3 = Int(readU8(vobSample, bo + 3))
                let b4 = Int(readU8(vobSample, bo + 4))
                let b5 = Int(readU8(vobSample, bo + 5))

                let x1 = ((b0 & 0x3F) << 4) | (b1 >> 4)
                let x2 = ((b1 & 0x03) << 8) | b2
                let y1 = ((b3 & 0x3F) << 4) | (b4 >> 4)
                let y2 = ((b4 & 0x03) << 8) | b5
                guard x2 > x1, y2 > y1, x2 <= 720, y2 <= 600 else { continue }

                let frameH = max(defaultFrameHeight, y2 > 480 ? 576 : 480)
                let up = Int(readU8(vobSample, bo + 6) & 0x3F)
                let down = Int(readU8(vobSample, bo + 7) & 0x3F)
                let left = Int(readU8(vobSample, bo + 8) & 0x3F)
                let right = Int(readU8(vobSample, bo + 9) & 0x3F)
                let cmdBytes = (0..<8).map { readU8(vobSample, bo + 10 + $0) }
                buttons.append(DvdMenuButton(
                    index: btnOfn + i + 1,
                    x1: x1,
                    y1: y1,
                    x2: x2,
                    y2: y2,
                    frameWidth: 720,
                    frameHeight: frameH,
                    up: up,
                    down: down,
                    left: left,
                    right: right,
                    action: decodeVmCommand(cmdBytes)
                ))
            }

            if !buttons.isEmpty {
                return buttons
            }
        }
        return []
    }

    static func decodeVmCommand(_ bytes: [UInt8]) -> DvdMenuAction {
        guard bytes.count == 8 else { return .unknown(hex: "") }
        let b0 = bytes[0]
        let b1 = bytes[1]
        if b0 == 0x20 && b1 == 0x04 {
            let pgcn = (Int(bytes[6]) << 8) | Int(bytes[7])
            if pgcn > 0 { return .linkMenuPgc(pgcIndex: pgcn - 1) }
        } else if b0 == 0x20 && b1 == 0x07 {
            let cn = Int(bytes[7])
            if cn > 0 { return .linkCell(cellNumber: cn) }
        } else if b0 == 0x30 && b1 == 0x02 {
            let tt = Int(bytes[5])
            if tt > 0 { return .jumpGlobalTitle(titleNumber: tt) }
        } else if b0 == 0x30 && b1 == 0x03 {
            let tt = Int(bytes[5])
            if tt > 0 { return .jumpVtsTitle(titleNumber: tt) }
        } else if b0 == 0x30 && b1 == 0x06 {
            let vts = Int(bytes[4])
            return .jumpRootMenu(vtsNumber: vts > 0 ? vts : nil)
        } else if b0 == 0x30 && b1 == 0x08 {
            return .jumpRootMenu(vtsNumber: nil)
        }
        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        return .unknown(hex: hex)
    }

    static func pickStartMenu(menus: [DvdMenuPgc], primaryVts: Int?) -> DvdMenuPgc? {
        let withButtonsAndDur = menus.filter { !$0.buttons.isEmpty && $0.durationSeconds >= 1.0 }
        if let primaryVts,
           let m = withButtonsAndDur.first(where: { $0.vtsNumber == primaryVts && $0.menuType == 0x03 }) {
            return m
        }
        if let m = withButtonsAndDur.first(where: { $0.isStartCandidate }) {
            return m
        }
        if let m = withButtonsAndDur.first {
            return m
        }
        if let primaryVts,
           let m = menus.first(where: { $0.vtsNumber == primaryVts && $0.menuType == 0x03 && $0.durationSeconds >= 1.0 }) {
            return m
        }
        if let m = menus.first(where: { $0.isStartCandidate && $0.durationSeconds >= 1.0 }) {
            return m
        }
        return menus.first(where: { $0.durationSeconds >= 1.0 }) ?? menus.first
    }

    static func parseVtsIfo(
        vtsNumber: Int,
        data: Data,
        vtsTotalBytes: Int64
    ) -> [DvdPgcItem] {
        guard data.count >= 0x204,
              data.subdata(in: data.startIndex..<(data.startIndex + 12)) == signature else {
            return []
        }

        let audioStreams = parseAudioStreams(data)
        let pgciSector = readU32BE(data, 0xCC)
        guard pgciSector > 0 else { return [] }
        let pgciOffset = Int(Int64(pgciSector) * sectorSize)
        guard pgciOffset + 8 <= data.count else { return [] }

        let numPGCs = Int(readU16BE(data, pgciOffset))
        guard numPGCs > 0, numPGCs <= 512 else { return [] }

        var rawPgcs: [DvdPgcItem] = []
        var seenSignatures: Set<[String]> = []

        for i in 0..<numPGCs {
            let srpOffset = pgciOffset + 8 + (i * 8)
            guard srpOffset + 8 <= data.count else { break }
            let pgcRelOffset = Int(readU32BE(data, srpOffset + 4))
            let pgcStart = pgciOffset + pgcRelOffset
            guard pgcRelOffset > 0, pgcStart + 0xEC <= data.count else { continue }

            let numPrograms = Int(readU8(data, pgcStart + 0x02))
            let numCells = Int(readU8(data, pgcStart + 0x03))
            let durationSec = decodeBcdTime(data, offset: pgcStart + 0x04)
            guard durationSec >= minPgcSeconds else { continue }

            let cellInfoOffset = Int(readU16BE(data, pgcStart + 0xE8))
            guard cellInfoOffset > 0, numCells > 0 else { continue }
            let cellTableStart = pgcStart + cellInfoOffset

            var cells: [DvdCell] = []
            cells.reserveCapacity(numCells)
            var totalBytes: Int64 = 0
            var cellStartTimes: [Double] = []
            var runningSec: Double = 0

            for c in 0..<numCells {
                let cOff = cellTableStart + (c * 24)
                guard cOff + 24 <= data.count else { break }
                let cellDur = decodeBcdTime(data, offset: cOff + 0x04)
                let firstSector = readU32BE(data, cOff + 0x08)
                let lastSector = readU32BE(data, cOff + 0x14)
                guard lastSector >= firstSector else { continue }

                let rawByteStart = Int64(firstSector) * sectorSize
                let rawByteEnd = min((Int64(lastSector) + 1) * sectorSize, vtsTotalBytes)
                guard rawByteEnd > rawByteStart else { continue }

                let clampedLast = UInt32(max(Int64(firstSector), (rawByteEnd - 1) / sectorSize))
                cellStartTimes.append(runningSec)
                runningSec += max(cellDur, 0)
                let byteLen = rawByteEnd - rawByteStart
                totalBytes += byteLen
                cells.append(DvdCell(
                    index: c,
                    firstSector: firstSector,
                    lastSector: clampedLast,
                    durationSeconds: cellDur
                ))
            }

            guard !cells.isEmpty, totalBytes > 0 else { continue }

            let sig = cells.map { "\($0.firstSector)-\($0.lastSector)" }
            if !seenSignatures.insert(sig).inserted {
                continue
            }

            let effectiveDuration = durationSec > 0 ? durationSec : runningSec
            let chapters = parseChapters(
                data: data,
                pgcStart: pgcStart,
                numPrograms: numPrograms,
                cellStartTimes: cellStartTimes
            )

            rawPgcs.append(DvdPgcItem(
                vtsNumber: vtsNumber,
                pgcIndex: i,
                numPrograms: max(numPrograms, chapters.count),
                durationSeconds: effectiveDuration,
                cells: cells,
                chapters: chapters,
                audioStreams: audioStreams,
                isPlayAll: false,
                isExtra: false,
                totalBytes: totalBytes
            ))
        }

        return markPlayAllPgcs(rawPgcs)
    }

    static func buildDiscCatalog(fileId: String, pgcsByVts: [Int: [DvdPgcItem]]) -> DvdDiscCatalog {
        let nonEmpty = pgcsByVts.filter { !$0.value.isEmpty }
        guard !nonEmpty.isEmpty else {
            return DvdDiscCatalog(fileId: fileId, primaryVts: nil, episodes: [], playAllPgc: nil, extras: [])
        }

        // Choose the primary episode VTS: prefer VTS with most non-Play-All ~15–65 min PGCs,
        // else fall back to VTS with largest total non-Play-All duration.
        let primaryVts = nonEmpty.keys.max { a, b in
            let aList = (nonEmpty[a] ?? []).filter { !$0.isPlayAll }
            let bList = (nonEmpty[b] ?? []).filter { !$0.isPlayAll }
            let aEpCount = aList.filter { $0.durationSeconds >= 900 && $0.durationSeconds <= 3900 }.count
            let bEpCount = bList.filter { $0.durationSeconds >= 900 && $0.durationSeconds <= 3900 }.count
            if aEpCount != bEpCount { return aEpCount < bEpCount }
            let aDur = aList.reduce(0.0) { $0 + $1.durationSeconds }
            let bDur = bList.reduce(0.0) { $0 + $1.durationSeconds }
            if aDur != bDur { return aDur < bDur }
            return a > b
        }

        var episodes: [DvdPgcItem] = []
        var playAllPgc: DvdPgcItem?
        var extras: [DvdPgcItem] = []

        if let primaryVts, let primaryItems = nonEmpty[primaryVts] {
            let candidates = primaryItems.filter { !$0.isPlayAll }
            playAllPgc = primaryItems.filter(\.isPlayAll).max(by: { $0.durationSeconds < $1.durationSeconds })
            let medianDur = median(candidates.map(\.durationSeconds))
            let minEpisodeCutoff = (candidates.count >= 2 && medianDur >= 900) ? max(300.0, medianDur * 0.35) : 0.0

            var epCounter = 1
            for item in candidates.sorted(by: { $0.pgcIndex < $1.pgcIndex }) {
                if minEpisodeCutoff > 0 && item.durationSeconds < minEpisodeCutoff {
                    extras.append(withFlags(item, isExtra: true, episodeNumber: nil))
                } else {
                    episodes.append(withFlags(item, isExtra: false, episodeNumber: epCounter))
                    epCounter += 1
                }
            }
        }

        for vtsNum in nonEmpty.keys.sorted() where vtsNum != primaryVts {
            let items = (nonEmpty[vtsNum] ?? []).filter { !$0.isPlayAll }
            for item in items.sorted(by: { $0.pgcIndex < $1.pgcIndex }) {
                extras.append(withFlags(item, isExtra: true, episodeNumber: nil))
            }
        }

        return DvdDiscCatalog(
            fileId: fileId,
            primaryVts: primaryVts,
            episodes: episodes,
            playAllPgc: playAllPgc,
            extras: extras
        )
    }

    // MARK: - Classification Helpers

    private static func markPlayAllPgcs(_ items: [DvdPgcItem]) -> [DvdPgcItem] {
        guard items.count >= 2 else { return items }
        let sortedDurs = items.map(\.durationSeconds).sorted()
        let med = median(sortedDurs)

        return items.enumerated().map { idx, candidate in
            var coveredOthers = 0
            for (otherIdx, other) in items.enumerated() where otherIdx != idx {
                guard other.durationSeconds < candidate.durationSeconds else { continue }
                if coversAllCells(container: candidate.cells, subset: other.cells) {
                    coveredOthers += 1
                }
            }
            let byUnion = coveredOthers >= 2
            let byDuration = items.count >= 3 && med >= 600.0 && candidate.durationSeconds > med * 1.8
            if byUnion || byDuration {
                return DvdPgcItem(
                    vtsNumber: candidate.vtsNumber,
                    pgcIndex: candidate.pgcIndex,
                    numPrograms: candidate.numPrograms,
                    durationSeconds: candidate.durationSeconds,
                    cells: candidate.cells,
                    chapters: candidate.chapters,
                    audioStreams: candidate.audioStreams,
                    isPlayAll: true,
                    isExtra: candidate.isExtra,
                    totalBytes: candidate.totalBytes,
                    episodeNumber: candidate.episodeNumber
                )
            }
            return candidate
        }
    }

    private static func coversAllCells(container: [DvdCell], subset: [DvdCell]) -> Bool {
        guard !subset.isEmpty else { return false }
        let merged = mergeSectorRanges(container)
        for cell in subset {
            let covered = merged.contains { cell.firstSector >= $0.0 && cell.lastSector <= $0.1 }
            if !covered { return false }
        }
        return true
    }

    private static func mergeSectorRanges(_ cells: [DvdCell]) -> [(UInt32, UInt32)] {
        let sorted = cells.map { ($0.firstSector, $0.lastSector) }.sorted { $0.0 < $1.0 }
        var out: [(UInt32, UInt32)] = []
        for range in sorted {
            if let last = out.last, UInt64(range.0) <= UInt64(last.1) + 1 {
                out[out.count - 1] = (last.0, max(last.1, range.1))
            } else {
                out.append(range)
            }
        }
        return out
    }

    private static func withFlags(_ item: DvdPgcItem, isExtra: Bool, episodeNumber: Int?) -> DvdPgcItem {
        DvdPgcItem(
            vtsNumber: item.vtsNumber,
            pgcIndex: item.pgcIndex,
            numPrograms: item.numPrograms,
            durationSeconds: item.durationSeconds,
            cells: item.cells,
            chapters: item.chapters,
            audioStreams: item.audioStreams,
            isPlayAll: item.isPlayAll,
            isExtra: isExtra,
            totalBytes: item.totalBytes,
            episodeNumber: episodeNumber
        )
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let mid = s.count / 2
        return s.count % 2 == 0 ? (s[mid - 1] + s[mid]) / 2.0 : s[mid]
    }

    // MARK: - Binary Field Decoders

    private static func parseAudioStreams(_ data: Data) -> [DvdAudioStream] {
        guard data.count >= 0x204 else { return [] }
        let count = min(Int(readU16BE(data, 0x202)), 8)
        guard count > 0 else { return [] }

        var streams: [DvdAudioStream] = []
        for i in 0..<count {
            let off = 0x204 + (i * 8)
            guard off + 8 <= data.count else { break }
            let channels = Int(readU8(data, off + 1) & 0x07) + 1
            let b2 = readU8(data, off + 2)
            let b3 = readU8(data, off + 3)
            let lang: String?
            if b2 >= 0x20 && b2 <= 0x7E && b3 >= 0x20 && b3 <= 0x7E {
                lang = String(bytes: [b2, b3], encoding: .ascii)?.lowercased()
            } else {
                lang = nil
            }
            let codeExt = readU8(data, off + 5)
            streams.append(DvdAudioStream(
                index: i,
                languageCode: lang,
                codeExtension: codeExt,
                channels: channels
            ))
        }
        return streams
    }

    private static func parseChapters(
        data: Data,
        pgcStart: Int,
        numPrograms: Int,
        cellStartTimes: [Double]
    ) -> [DvdChapter] {
        guard numPrograms > 0, !cellStartTimes.isEmpty else { return [] }
        let pmapRel = Int(readU16BE(data, pgcStart + 0xE6))
        guard pmapRel > 0 else {
            return (0..<min(numPrograms, cellStartTimes.count)).map { idx in
                DvdChapter(index: idx, startSeconds: cellStartTimes[idx])
            }
        }
        let pmapStart = pgcStart + pmapRel
        var chapters: [DvdChapter] = []
        for p in 0..<numPrograms {
            guard pmapStart + p < data.count else { break }
            let entryCellIdx = Int(readU8(data, pmapStart + p)) - 1
            let startSec = (entryCellIdx >= 0 && entryCellIdx < cellStartTimes.count)
                ? cellStartTimes[entryCellIdx]
                : 0.0
            chapters.append(DvdChapter(index: p, startSeconds: startSec))
        }
        return chapters
    }

    private static func decodeBcd(_ byte: UInt8) -> Int {
        Int((byte >> 4) * 10 + (byte & 0x0F))
    }

    private static func decodeBcdTime(_ data: Data, offset: Int) -> Double {
        guard offset + 4 <= data.count else { return 0 }
        let hh = decodeBcd(readU8(data, offset))
        let mm = decodeBcd(readU8(data, offset + 1))
        let ss = decodeBcd(readU8(data, offset + 2))
        let frameByte = readU8(data, offset + 3)
        let fpsFlag = (frameByte >> 6) & 0x03
        let fps: Double = (fpsFlag == 3) ? 29.97 : (fpsFlag == 1 ? 25.0 : 30.0)
        let frames = decodeBcd(frameByte & 0x3F)
        let frac = fps > 0 ? min(Double(frames) / fps, 0.999) : 0.0
        return Double(hh * 3600 + mm * 60 + ss) + frac
    }

    private static func readU8(_ data: Data, _ offset: Int) -> UInt8 {
        data[data.startIndex + offset]
    }

    private static func readU16BE(_ data: Data, _ offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private static func readU32BE(_ data: Data, _ offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }
}
