import Foundation
import Network

struct IsoVobSegment: Hashable {
    let fileName: String
    let byteOffset: Int64
    let byteLength: Int64
}

struct IsoTitleSet: Identifiable, Hashable {
    let vtsNumber: Int
    let segments: [IsoVobSegment]
    let totalBytes: Int64

    var id: Int { vtsNumber }
    var displayName: String { String(format: "Title %02d", vtsNumber) }
    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

final class LocalStreamProxy: ObservableObject {
    static let shared = LocalStreamProxy()
    static let port: UInt16 = 8765
    static let blockSize: Int64 = 1_048_576
    static let maxCacheBytes: Int64 = 48 * 1_048_576
    static let minIsoTitleBytes: Int64 = 15 * 1_048_576
    fileprivate static let maxCacheServeRange: Int64 = 2 * blockSize

    @MainActor @Published private(set) var lastStatus: String = "Proxy idle"

    private let queue = DispatchQueue(label: "com.drake.drivestream.proxy", qos: .userInitiated)
    private var listener: NWListener?
    private var activeHandlers: [ObjectIdentifier: ProxyConnectionHandler] = [:]
    private var readyWaiters: [CheckedContinuation<Int, Never>] = []

    // Thread-safe 1 MB aligned LRU block cache (max 48 MB)
    private let cacheLock = NSLock()
    private var activeCacheFileId: String?
    private var blockCache: [String: Data] = [:]
    private var cacheOrder: [String] = []
    private var cachedBytes: Int64 = 0
    private var inFlightBlocks: Set<String> = []
    private var inFlightWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var fileSizes: [String: Int64] = [:]
    private var isoStructureCache: [String: IsoDiscStructure] = [:]
    private var isoCatalogCache: [String: DvdDiscCatalog] = [:]
    private var isoAllPgcsCache: [String: [Int: [DvdPgcItem]]] = [:]
    private var isoMenusCache: [String: DvdDiscMenus] = [:]

    private init() {}

    func start() {
        queue.async { [weak self] in
            self?.ensureListenerRunning()
        }
    }

    func ensureReady() async -> Int {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: Int(Self.port))
                    return
                }
                self.ensureListenerRunning()
                if self.listener?.state == .ready {
                    continuation.resume(returning: Int(Self.port))
                    return
                }
                self.readyWaiters.append(continuation)
                self.queue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    self?.flushReadyWaiters()
                }
            }
        }
    }

    func streamURL(for fileId: String, isIso: Bool = false, port: Int = Int(LocalStreamProxy.port)) -> URL? {
        if isIso {
            let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
            let suffix = fileId.lowercased().hasSuffix(".iso") ? "" : ".iso"
            return URL(string: "http://127.0.0.1:\(port)/stream/\(encoded)\(suffix)")
        }
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port
        components.path = "/stream"
        components.queryItems = [URLQueryItem(name: "fileId", value: fileId)]
        return components.url
    }

    func virtualVobURL(for fileId: String, vtsNumber: Int, port: Int = Int(LocalStreamProxy.port)) -> URL? {
        let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
        return URL(string: "http://127.0.0.1:\(port)/vob/\(encoded)/\(String(format: "%02d", vtsNumber)).vob")
    }

    func virtualPgcURL(for fileId: String, vtsNumber: Int, pgcIndex: Int, port: Int = Int(LocalStreamProxy.port)) -> URL? {
        let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
        return URL(string: "http://127.0.0.1:\(port)/iso/\(encoded)/vts/\(vtsNumber)/pgc/\(pgcIndex).vob")
    }

    func virtualMenuURL(for fileId: String, vtsNumber: Int, menuPgcIndex: Int, port: Int = Int(LocalStreamProxy.port)) -> URL? {
        let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
        return URL(string: "http://127.0.0.1:\(port)/iso/\(encoded)/menu/\(vtsNumber)/\(menuPgcIndex).vob")
    }

    func clearCache() {
        let waiters = resetCacheState()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func resetCacheState() -> [CheckedContinuation<Void, Never>] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        blockCache.removeAll()
        cacheOrder.removeAll()
        cachedBytes = 0
        activeCacheFileId = nil
        isoStructureCache.removeAll()
        isoCatalogCache.removeAll()
        isoAllPgcsCache.removeAll()
        isoMenusCache.removeAll()
        let pending = inFlightWaiters.values.flatMap { $0 }
        inFlightWaiters.removeAll()
        return pending
    }

    func scanIsoTitles(fileId: String, includeSmall: Bool = false) async throws -> [IsoTitleSet] {
        let structure = try await scanIsoStructure(fileId: fileId)
        let titles = structure.titles
        return includeSmall ? titles : titles.filter { $0.totalBytes >= Self.minIsoTitleBytes }
    }

    func scanDiscCatalog(fileId: String) async throws -> DvdDiscCatalog {
        if let cached = cachedCatalogLocked(for: fileId) {
            return cached
        }
        let structure = try await scanIsoStructure(fileId: fileId)
        publishStatus("Parsing DVD .IFO episode tables…")

        var pgcsByVts: [Int: [DvdPgcItem]] = [:]
        for title in structure.titles {
            let vtsNum = title.vtsNumber
            guard let ifoSegs = structure.ifosByVts[vtsNum], !ifoSegs.isEmpty else { continue }
            let ifoSize = ifoSegs.reduce(Int64(0)) { $0 + $1.byteLength }
            guard ifoSize >= 0x204, ifoSize <= 4 * 1024 * 1024 else { continue }
            var ifoData = Data()
            ifoData.reserveCapacity(Int(ifoSize))
            for seg in ifoSegs {
                let chunk = try await readIsoBytes(fileId: fileId, offset: seg.byteOffset, length: Int(seg.byteLength))
                ifoData.append(chunk)
            }
            let parsed = DvdIfoParser.parseVtsIfo(vtsNumber: vtsNum, data: ifoData, vtsTotalBytes: title.totalBytes)
            if !parsed.isEmpty {
                pgcsByVts[vtsNum] = parsed
            }
        }

        let catalog = DvdIfoParser.buildDiscCatalog(fileId: fileId, pgcsByVts: pgcsByVts)
        storeCatalogLocked(catalog, allPgcs: pgcsByVts, for: fileId)
        publishStatus("Disc ready: \(catalog.episodes.count) ep, \(catalog.extras.count) extras")
        return catalog
    }

    fileprivate func resolvePgcStreamSegments(fileId: String, vtsNumber: Int, pgcIndex: Int) async throws -> (pgc: DvdPgcItem, segments: [IsoVobSegment], totalBytes: Int64)? {
        let structure = try await scanIsoStructure(fileId: fileId)
        _ = try await scanDiscCatalog(fileId: fileId)
        guard let title = structure.titles.first(where: { $0.vtsNumber == vtsNumber }) else {
            return nil
        }
        guard let pgc = cachedPgcLocked(fileId: fileId, vtsNumber: vtsNumber, pgcIndex: pgcIndex) else {
            return nil
        }
        let slices = Self.mapCellsToIsoSegments(cells: pgc.cells, vtsSegments: title.segments)
        let total = slices.reduce(Int64(0)) { $0 + $1.byteLength }
        guard total > 0 else { return nil }
        return (pgc, slices, total)
    }

    func scanDiscMenus(fileId: String, primaryVts: Int? = nil) async throws -> DvdDiscMenus {
        if let cached = cachedMenusLocked(for: fileId) {
            return cached
        }
        let structure = try await scanIsoStructure(fileId: fileId)
        let resolvedPrimaryVts: Int?
        if let primaryVts {
            resolvedPrimaryVts = primaryVts
        } else {
            resolvedPrimaryVts = (try? await scanDiscCatalog(fileId: fileId))?.primaryVts
        }

        publishStatus("Scanning DVD menu screens & buttons…")
        var titleTable: [DvdTitlePointer] = []
        var allMenus: [DvdMenuPgc] = []

        func readSegments(_ segs: [IsoVobSegment], maxBytes: Int64) async throws -> Data {
            let total = segs.reduce(Int64(0)) { $0 + $1.byteLength }
            guard total > 0, total <= maxBytes else { return Data() }
            var out = Data()
            out.reserveCapacity(Int(total))
            for seg in segs {
                out.append(try await readIsoBytes(fileId: fileId, offset: seg.byteOffset, length: Int(seg.byteLength)))
            }
            return out
        }

        if !structure.vmgIfo.isEmpty {
            let vmgData = try await readSegments(structure.vmgIfo, maxBytes: 4 * 1024 * 1024)
            titleTable = DvdIfoParser.parseVmgTitleTable(data: vmgData)
            let vmgVobTotal = structure.vmgMenuVob.reduce(Int64(0)) { $0 + $1.byteLength }
            if vmgVobTotal > 0 {
                let parsed = DvdIfoParser.parseMenuPgciUt(vtsNumber: 0, data: vmgData, menuVobTotalBytes: vmgVobTotal)
                allMenus.append(contentsOf: parsed)
            }
        }

        let orderedVtsKeys = structure.menuVobsByVts.keys.sorted { a, b in
            if a == resolvedPrimaryVts { return true }
            if b == resolvedPrimaryVts { return false }
            return a < b
        }
        for vtsNum in orderedVtsKeys {
            guard let ifoSegs = structure.ifosByVts[vtsNum],
                  let vobSegs = structure.menuVobsByVts[vtsNum],
                  !ifoSegs.isEmpty, !vobSegs.isEmpty else { continue }
            let ifoData = try await readSegments(ifoSegs, maxBytes: 4 * 1024 * 1024)
            let vobTotal = vobSegs.reduce(Int64(0)) { $0 + $1.byteLength }
            let parsed = DvdIfoParser.parseMenuPgciUt(vtsNumber: vtsNum, data: ifoData, menuVobTotalBytes: vobTotal)
            allMenus.append(contentsOf: parsed)
        }

        // Probe first NAV packs (up to 4 MB per menu PGC) to extract real DVD button hitboxes.
        let chunkSize = 512 * 1024
        let maxProbeBytes: Int64 = 4 * 1024 * 1024
        var scannedCount = 0
        for idx in allMenus.indices {
            guard scannedCount < 24 else { break }
            let menu = allMenus[idx]
            let menuVobSegs = menu.vtsNumber == 0 ? structure.vmgMenuVob : (structure.menuVobsByVts[menu.vtsNumber] ?? [])
            guard !menuVobSegs.isEmpty else { continue }
            let isoSlices = Self.mapCellsToIsoSegments(cells: menu.cells, vtsSegments: menuVobSegs)
            guard !isoSlices.isEmpty else { continue }
            scannedCount += 1

            var probed: Int64 = 0
            for slice in isoSlices {
                var offsetInSlice: Int64 = 0
                while offsetInSlice < slice.byteLength && probed < maxProbeBytes {
                    let take = Int(min(Int64(chunkSize), min(slice.byteLength - offsetInSlice, maxProbeBytes - probed)))
                    let alignedTake = (take / 2048) * 2048
                    guard alignedTake >= 2048 else { break }
                    let sample = (try? await readIsoBytes(fileId: fileId, offset: slice.byteOffset + offsetInSlice, length: alignedTake)) ?? Data()
                    if sample.isEmpty { break }
                    let buttons = DvdIfoParser.parsePciButtons(in: sample, defaultFrameHeight: menu.frameHeight)
                    if !buttons.isEmpty {
                        allMenus[idx].buttons = buttons
                        probed = maxProbeBytes
                        break
                    }
                    offsetInSlice += Int64(alignedTake)
                    probed += Int64(alignedTake)
                }
                if probed >= maxProbeBytes { break }
            }
        }

        let startMenu = DvdIfoParser.pickStartMenu(menus: allMenus, primaryVts: resolvedPrimaryVts)
        let menus = DvdDiscMenus(menus: allMenus, titleTable: titleTable, startMenu: startMenu)
        storeMenusLocked(menus, for: fileId)
        publishStatus(startMenu != nil ? "Menu ready (\(allMenus.count) screens)" : "No DVD menu screens found")
        return menus
    }

    fileprivate func resolveMenuStreamSegments(fileId: String, vtsNumber: Int, menuPgcIndex: Int) async throws -> (segments: [IsoVobSegment], totalBytes: Int64)? {
        let structure = try await scanIsoStructure(fileId: fileId)
        let menus = try await scanDiscMenus(fileId: fileId)
        guard let menu = menus.menus.first(where: { $0.vtsNumber == vtsNumber && $0.menuPgcIndex == menuPgcIndex }) else {
            return nil
        }
        let vobSegs = vtsNumber == 0 ? structure.vmgMenuVob : (structure.menuVobsByVts[vtsNumber] ?? [])
        guard !vobSegs.isEmpty else { return nil }
        let slices = Self.mapCellsToIsoSegments(cells: menu.cells, vtsSegments: vobSegs)
        let total = slices.reduce(Int64(0)) { $0 + $1.byteLength }
        guard total > 0 else { return nil }
        return (slices, total)
    }

    private func scanIsoStructure(fileId: String) async throws -> IsoDiscStructure {
        if let cached = cachedStructureLocked(for: fileId) {
            return cached
        }

        ensureCacheForFile(fileId: fileId)
        publishStatus("Scanning DVD VIDEO_TS structure…")

        let totalSize = try await ensureTotalSize(fileId: fileId)
        let reader = IsoDiscReader(totalSize: totalSize) { [weak self] offset, length in
            guard let self else { throw IsoReaderError.cancelled }
            return try await self.readIsoBytes(fileId: fileId, offset: offset, length: length)
        }

        let structure = try await reader.scanStructure()
        storeStructureLocked(structure, for: fileId)
        return structure
    }

    private func cachedStructureLocked(for fileId: String) -> IsoDiscStructure? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return isoStructureCache[fileId]
    }

    private func storeStructureLocked(_ structure: IsoDiscStructure, for fileId: String) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if activeCacheFileId == fileId || activeCacheFileId == nil {
            isoStructureCache[fileId] = structure
        }
    }

    private func cachedCatalogLocked(for fileId: String) -> DvdDiscCatalog? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return isoCatalogCache[fileId]
    }

    private func storeCatalogLocked(_ catalog: DvdDiscCatalog, allPgcs: [Int: [DvdPgcItem]], for fileId: String) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if activeCacheFileId == fileId || activeCacheFileId == nil {
            isoCatalogCache[fileId] = catalog
            isoAllPgcsCache[fileId] = allPgcs
        }
    }

    private func cachedPgcLocked(fileId: String, vtsNumber: Int, pgcIndex: Int) -> DvdPgcItem? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return isoAllPgcsCache[fileId]?[vtsNumber]?.first(where: { $0.pgcIndex == pgcIndex })
    }

    private func cachedMenusLocked(for fileId: String) -> DvdDiscMenus? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return isoMenusCache[fileId]
    }

    private func storeMenusLocked(_ menus: DvdDiscMenus, for fileId: String) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if activeCacheFileId == fileId || activeCacheFileId == nil {
            isoMenusCache[fileId] = menus
        }
    }

    fileprivate static func mapCellsToIsoSegments(cells: [DvdCell], vtsSegments: [IsoVobSegment]) -> [IsoVobSegment] {
        var merged: [IsoVobSegment] = []
        for cell in cells where cell.vtsByteLength > 0 {
            let cellStart = cell.vtsByteOffset
            let cellEnd = cellStart + cell.vtsByteLength - 1
            var cursor: Int64 = 0
            for seg in vtsSegments {
                let segStart = cursor
                let segEnd = cursor + seg.byteLength - 1
                cursor += seg.byteLength
                if segEnd < cellStart { continue }
                if segStart > cellEnd { break }
                let localStart = max(cellStart, segStart) - segStart
                let localEnd = min(cellEnd, segEnd) - segStart
                let isoStart = seg.byteOffset + localStart
                let isoLen = localEnd - localStart + 1
                if let last = merged.last, last.byteOffset + last.byteLength == isoStart {
                    merged[merged.count - 1] = IsoVobSegment(
                        fileName: last.fileName,
                        byteOffset: last.byteOffset,
                        byteLength: last.byteLength + isoLen
                    )
                } else {
                    merged.append(IsoVobSegment(fileName: seg.fileName, byteOffset: isoStart, byteLength: isoLen))
                }
            }
        }
        return merged
    }

    fileprivate func publishStatus(_ message: String) {
        Task { @MainActor [weak self] in
            self?.lastStatus = message
        }
    }

    // MARK: - Block Cache Helpers

    fileprivate func ensureCacheForFile(fileId: String) {
        let waiters = ensureCacheForFileSync(fileId: fileId)
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func ensureCacheForFileSync(fileId: String) -> [CheckedContinuation<Void, Never>] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        var waiters: [CheckedContinuation<Void, Never>] = []
        if let active = activeCacheFileId, active != fileId {
            blockCache.removeAll()
            cacheOrder.removeAll()
            cachedBytes = 0
            isoStructureCache.removeAll()
            isoCatalogCache.removeAll()
            isoAllPgcsCache.removeAll()
            isoMenusCache.removeAll()
            waiters = inFlightWaiters.values.flatMap { $0 }
            inFlightWaiters.removeAll()
        }
        activeCacheFileId = fileId
        return waiters
    }

    fileprivate func recordFileSize(fileId: String, totalSize: Int64) {
        guard totalSize > 0 else { return }
        cacheLock.lock()
        fileSizes[fileId] = totalSize
        cacheLock.unlock()
    }

    fileprivate func knownFileSize(fileId: String) -> Int64? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return fileSizes[fileId]
    }

    fileprivate func ensureTotalSize(fileId: String) async throws -> Int64 {
        if let existing = knownFileSize(fileId: fileId) {
            return existing
        }
        let block0 = try await fetchOrGetBlock(fileId: fileId, blockIndex: 0)
        if let resolved = knownFileSize(fileId: fileId) {
            return resolved
        }
        guard !block0.isEmpty else {
            throw IsoReaderError.invalidSize
        }
        return Int64(block0.count)
    }

    fileprivate func readIsoBytes(fileId: String, offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length > 0 else { return Data() }
        let totalSize = try await ensureTotalSize(fileId: fileId)
        guard offset < totalSize else { return Data() }
        let clampedLen = Int(min(Int64(length), totalSize - offset))
        var out = Data()
        out.reserveCapacity(clampedLen)

        var pos = offset
        let endExclusive = offset + Int64(clampedLen)
        while pos < endExclusive {
            let blockIndex = pos / Self.blockSize
            let offsetInBlock = Int(pos % Self.blockSize)
            let block = try await fetchOrGetBlock(fileId: fileId, blockIndex: blockIndex)
            if offsetInBlock >= block.count { break }
            let take = min(block.count - offsetInBlock, Int(endExclusive - pos))
            let startIdx = block.startIndex + offsetInBlock
            out.append(block[startIdx..<(startIdx + take)])
            pos += Int64(take)
        }
        return out
    }

    private enum BlockClaimResult {
        case hit(Data)
        case wait
        case fetch
        case cancelled
    }

    private func claimBlockSync(fileId: String, key: String) -> BlockClaimResult {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard activeCacheFileId == fileId else { return .cancelled }
        if let hit = blockCache[key] {
            touchCacheKeyLocked(key)
            return .hit(hit)
        }
        if inFlightBlocks.contains(key) {
            return .wait
        }
        inFlightBlocks.insert(key)
        return .fetch
    }

    private func waitForInFlightBlock(key: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            cacheLock.lock()
            if inFlightBlocks.contains(key) {
                inFlightWaiters[key, default: []].append(continuation)
                cacheLock.unlock()
            } else {
                cacheLock.unlock()
                continuation.resume()
            }
        }
    }

    private func finishBlockFetchSync(fileId: String, key: String, data: Data?) -> [CheckedContinuation<Void, Never>] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let data, Int64(data.count) <= Self.blockSize, activeCacheFileId == fileId {
            if let prev = blockCache[key] {
                cachedBytes -= Int64(prev.count)
            }
            blockCache[key] = data
            cachedBytes += Int64(data.count)
            touchCacheKeyLocked(key)
            while cachedBytes > Self.maxCacheBytes, let oldest = cacheOrder.first {
                cacheOrder.removeFirst()
                if let removed = blockCache.removeValue(forKey: oldest) {
                    cachedBytes -= Int64(removed.count)
                }
            }
        }
        inFlightBlocks.remove(key)
        return inFlightWaiters.removeValue(forKey: key) ?? []
    }

    fileprivate func fetchOrGetBlock(fileId: String, blockIndex: Int64) async throws -> Data {
        ensureCacheForFile(fileId: fileId)
        let key = "\(fileId):\(blockIndex)"

        while true {
            switch claimBlockSync(fileId: fileId, key: key) {
            case .hit(let data):
                return data
            case .cancelled:
                throw IsoReaderError.cancelled
            case .wait:
                await waitForInFlightBlock(key: key)
            case .fetch:
                var fetched: Data?
                defer {
                    let waiters = finishBlockFetchSync(fileId: fileId, key: key, data: fetched)
                    for waiter in waiters {
                        waiter.resume()
                    }
                }

                let blockStart = blockIndex * Self.blockSize
                var blockEnd = blockStart + Self.blockSize - 1
                if let total = knownFileSize(fileId: fileId) {
                    guard blockStart < total else { return Data() }
                    blockEnd = min(blockEnd, total - 1)
                }

                let (data, totalSize) = try await downloadDriveRange(fileId: fileId, start: blockStart, end: blockEnd)
                if let totalSize, totalSize > 0 {
                    recordFileSize(fileId: fileId, totalSize: totalSize)
                }
                fetched = data
                return data
            }
        }
    }

    private func touchCacheKeyLocked(_ key: String) {
        if let idx = cacheOrder.firstIndex(of: key) {
            cacheOrder.remove(at: idx)
        }
        cacheOrder.append(key)
    }

    private func downloadDriveRange(fileId: String, start: Int64, end: Int64) async throws -> (Data, Int64?) {
        guard let url = URL(
            string: "https://www.googleapis.com/drive/v3/files/\(fileId)?alt=media&acknowledgeAbuse=true&supportsAllDrives=true"
        ) else {
            throw IsoReaderError.invalidURL
        }

        let rangeHeader = "bytes=\(start)-\(end)"
        for attempt in 0..<2 {
            let token = attempt == 0
                ? try await AuthManager.shared.validAccessToken()
                : try await AuthManager.shared.refreshAccessToken()

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue(rangeHeader, forHTTPHeaderField: "Range")

            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 60

            let redirectDelegate = AuthRedirectDelegate(accessToken: token, rangeHeader: rangeHeader)
            let session = URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw IsoReaderError.httpError(0)
            }
            if http.statusCode == 401 && attempt == 0 {
                continue
            }
            guard http.statusCode == 200 || http.statusCode == 206 else {
                throw IsoReaderError.httpError(http.statusCode)
            }

            let contentRange = http.value(forHTTPHeaderField: "Content-Range")
            var totalSize = parseTotalFromContentRange(contentRange)
            if totalSize == nil && http.statusCode == 200 {
                totalSize = Int64(http.value(forHTTPHeaderField: "Content-Length") ?? "") ?? Int64(data.count)
            }
            return (data, totalSize)
        }
        throw IsoReaderError.httpError(401)
    }

    // MARK: - Listener Setup

    private func ensureListenerRunning() {
        if let listener {
            switch listener.state {
            case .ready, .setup:
                return
            default:
                break
            }
        }

        listener?.cancel()

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: Self.port)!
        )

        do {
            let newListener = try NWListener(using: parameters)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.publishStatus("Proxy listening :\(Self.port)")
                    self.flushReadyWaiters()
                case .waiting(let err):
                    self.publishStatus("Proxy waiting: \(err.localizedDescription)")
                case .failed(let err):
                    self.publishStatus("Proxy failed: \(err.localizedDescription)")
                    self.listener = nil
                    self.flushReadyWaiters()
                case .cancelled:
                    self.listener = nil
                    self.flushReadyWaiters()
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleNewConnection(connection)
            }
            newListener.start(queue: queue)
            self.listener = newListener
        } catch {
            publishStatus("Proxy error: \(error.localizedDescription)")
            self.listener = nil
            flushReadyWaiters()
        }
    }

    private func flushReadyWaiters() {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: Int(Self.port))
        }
    }

    private func handleNewConnection(_ connection: NWConnection) {
        let handler = ProxyConnectionHandler(connection: connection, queue: queue) { [weak self] finishedHandler in
            guard let self else { return }
            self.activeHandlers.removeValue(forKey: ObjectIdentifier(finishedHandler))
        }
        activeHandlers[ObjectIdentifier(handler)] = handler
        handler.start()
    }
}

// MARK: - Helpers

private final class AuthRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let accessToken: String
    private let rangeHeader: String

    init(accessToken: String, rangeHeader: String) {
        self.accessToken = accessToken
        self.rangeHeader = rangeHeader
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if let host = redirected.url?.host?.lowercased(),
           host.hasSuffix("googleapis.com") || host.hasSuffix("googleusercontent.com") {
            redirected.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        redirected.setValue(rangeHeader, forHTTPHeaderField: "Range")
        completionHandler(redirected)
    }
}

private struct ParsedRangeSpec {
    let start: Int64?
    let end: Int64?
    let suffix: Int64?
    let hasHeader: Bool
}

private struct ByteRange {
    let start: Int64
    let end: Int64
    let isPartial: Bool
}

private enum ProxyRoute {
    case stream(fileId: String, isIso: Bool)
    case virtualVob(fileId: String, vtsNumber: Int)
    case virtualPgcVob(fileId: String, vtsNumber: Int, pgcIndex: Int)
    case virtualMenuVob(fileId: String, vtsNumber: Int, menuPgcIndex: Int)
}

private func parseRangeSpec(_ rawHeader: String?) -> ParsedRangeSpec {
    let header = rawHeader?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard header.lowercased().hasPrefix("bytes=") else {
        return ParsedRangeSpec(start: nil, end: nil, suffix: nil, hasHeader: false)
    }
    let body = String(header.dropFirst(6)).components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? ""
    guard let dash = body.firstIndex(of: "-") else {
        return ParsedRangeSpec(start: nil, end: nil, suffix: nil, hasHeader: false)
    }
    let left = body[..<dash].trimmingCharacters(in: .whitespaces)
    let right = body[body.index(after: dash)...].trimmingCharacters(in: .whitespaces)
    if left.isEmpty {
        let suffix = Int64(right).flatMap { $0 > 0 ? $0 : nil }
        return ParsedRangeSpec(start: nil, end: nil, suffix: suffix, hasHeader: suffix != nil)
    }
    let start = Int64(left).flatMap { $0 >= 0 ? $0 : nil }
    let end = Int64(right).flatMap { $0 >= 0 ? $0 : nil }
    return ParsedRangeSpec(start: start, end: end, suffix: nil, hasHeader: start != nil)
}

private func resolveByteRange(_ spec: ParsedRangeSpec, totalSize: Int64) -> ByteRange? {
    guard totalSize > 0 else { return nil }
    guard spec.hasHeader else {
        return ByteRange(start: 0, end: totalSize - 1, isPartial: false)
    }
    if let suffix = spec.suffix {
        let start = max(totalSize - suffix, 0)
        return ByteRange(start: start, end: totalSize - 1, isPartial: true)
    }
    guard let start = spec.start else {
        return ByteRange(start: 0, end: totalSize - 1, isPartial: false)
    }
    guard start < totalSize else { return nil }
    let end = min(spec.end ?? (totalSize - 1), totalSize - 1)
    guard end >= start else { return nil }
    return ByteRange(start: start, end: end, isPartial: true)
}

private func parseTotalFromContentRange(_ contentRange: String?) -> Int64? {
    guard let contentRange, let slash = contentRange.lastIndex(of: "/") else { return nil }
    let raw = contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces)
    guard raw != "*", let value = Int64(raw), value > 0 else { return nil }
    return value
}

// MARK: - Independent Per-Connection Streaming Handler

private final class ProxyConnectionHandler: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onFinished: (ProxyConnectionHandler) -> Void

    private var requestBuffer = Data()
    private var activeTask: URLSessionDataTask?
    private var urlSession: URLSession?
    private var isClosed = false
    private var didRetryAuth = false

    private var requestMethod = "GET"
    private var targetFileId = ""
    private var isIsoRequest = false
    private var contentTypeOverride: String?
    private var effectiveRangeHeader = "bytes=0-"
    private var currentAccessToken = ""
    private var pendingSlices: [(start: Int64, end: Int64)] = []
    private var streamingSlices = false

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        onFinished: @escaping (ProxyConnectionHandler) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.onFinished = onFinished
        super.init()
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.teardown()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveHTTPHeader()
    }

    private func receiveHTTPHeader() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }

            if let data, !data.isEmpty {
                self.requestBuffer.append(data)
                if let range = self.requestBuffer.range(of: Data("\r\n\r\n".utf8)) {
                    let headerData = self.requestBuffer.subdata(in: 0..<range.lowerBound)
                    self.processRequestHeader(headerData)
                    return
                }
            }

            if isComplete || error != nil || self.requestBuffer.count > 65_536 {
                self.sendSimpleError(status: 400, message: "Bad Request")
                return
            }

            self.receiveHTTPHeader()
        }
    }

    private func processRequestHeader(_ headerData: Data) {
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            sendSimpleError(status: 400, message: "Invalid HTTP Header")
            return
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleError(status: 400, message: "Empty Request")
            return
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendSimpleError(status: 400, message: "Malformed Request Line")
            return
        }

        requestMethod = String(parts[0]).uppercased()
        guard requestMethod == "GET" || requestMethod == "HEAD" else {
            sendSimpleError(status: 405, message: "Method Not Allowed")
            return
        }

        let rawTarget = String(parts[1])
        let normalizedTarget = rawTarget.hasPrefix("http://") || rawTarget.hasPrefix("https://")
            ? rawTarget
            : "http://127.0.0.1" + rawTarget

        guard let components = URLComponents(string: normalizedTarget),
              let route = parseRoute(components: components) else {
            sendSimpleError(status: 404, message: "Not Found")
            return
        }

        var parsedRange: String?
        for line in lines.dropFirst() {
            if let colonIndex = line.firstIndex(of: ":") {
                let name = line[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
                if name == "range", !value.isEmpty {
                    parsedRange = value
                }
            }
        }
        let rangeSpec = parseRangeSpec(parsedRange)

        switch route {
        case .virtualPgcVob(let fileId, let vtsNumber, let pgcIndex):
            targetFileId = fileId
            contentTypeOverride = "video/mpeg"
            handleVirtualPgcVob(fileId: fileId, vtsNumber: vtsNumber, pgcIndex: pgcIndex, rangeSpec: rangeSpec)

        case .virtualMenuVob(let fileId, let vtsNumber, let menuPgcIndex):
            targetFileId = fileId
            contentTypeOverride = "video/mpeg"
            handleVirtualMenuVob(fileId: fileId, vtsNumber: vtsNumber, menuPgcIndex: menuPgcIndex, rangeSpec: rangeSpec)

        case .virtualVob(let fileId, let vtsNumber):
            targetFileId = fileId
            contentTypeOverride = "video/mpeg"
            handleVirtualVob(fileId: fileId, vtsNumber: vtsNumber, rangeSpec: rangeSpec)

        case .stream(let fileId, let isIso):
            targetFileId = fileId
            isIsoRequest = isIso
            contentTypeOverride = isIso ? "application/x-iso9660-image" : nil
            LocalStreamProxy.shared.ensureCacheForFile(fileId: fileId)

            let isSmallBounded = rangeSpec.start != nil && rangeSpec.end != nil &&
                rangeSpec.end! >= rangeSpec.start! &&
                (rangeSpec.end! - rangeSpec.start! + 1) <= LocalStreamProxy.maxCacheServeRange
            let isSuffix = (rangeSpec.suffix ?? 0) > 0

            if requestMethod == "HEAD" || isSmallBounded || isSuffix {
                handleCachedStreamRequest(fileId: fileId, rangeSpec: rangeSpec)
            } else {
                effectiveRangeHeader = parsedRange ?? "bytes=0-"
                startUpstreamRequest(forceRefresh: false)
            }
        }
    }

    private func parseRoute(components: URLComponents) -> ProxyRoute? {
        let path = components.path
        if path.hasPrefix("/iso/") {
            let parts = path.dropFirst("/iso/".count).split(separator: "/", omittingEmptySubsequences: true)
            // /iso/<fileId>/menu/<vtsNum>/<menuPgcIndex>.vob
            if parts.count == 4,
               parts[1].lowercased() == "menu",
               let vtsNumber = Int(parts[2]),
               vtsNumber >= 0 {
                let fileId = String(parts[0]).removingPercentEncoding ?? String(parts[0])
                let menuPart = String(parts[3]).lowercased()
                if menuPart.hasSuffix(".vob"),
                   let menuIdx = Int(menuPart.dropLast(4)),
                   menuIdx >= 0,
                   !fileId.isEmpty {
                    return .virtualMenuVob(fileId: fileId, vtsNumber: vtsNumber, menuPgcIndex: menuIdx)
                }
            }
            // /iso/<fileId>/vts/<vtsNum>/pgc/<pgcIndex>.vob
            guard parts.count == 5,
                  parts[1].lowercased() == "vts",
                  parts[3].lowercased() == "pgc",
                  let vtsNumber = Int(parts[2]),
                  vtsNumber > 0 else {
                return nil
            }
            let fileId = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let pgcPart = String(parts[4]).lowercased()
            guard pgcPart.hasSuffix(".vob"),
                  let pgcIndex = Int(pgcPart.dropLast(4)),
                  pgcIndex >= 0,
                  !fileId.isEmpty else {
                return nil
            }
            return .virtualPgcVob(fileId: fileId, vtsNumber: vtsNumber, pgcIndex: pgcIndex)
        }

        if path.hasPrefix("/vob/") {
            let parts = path.dropFirst("/vob/".count).split(separator: "/", omittingEmptySubsequences: true)
            guard parts.count == 2 else { return nil }
            let fileId = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let vobName = String(parts[1]).lowercased()
            guard vobName.hasSuffix(".vob"),
                  let vtsNumber = Int(vobName.dropLast(4)),
                  vtsNumber > 0,
                  !fileId.isEmpty else {
                return nil
            }
            return .virtualVob(fileId: fileId, vtsNumber: vtsNumber)
        }

        if path == "/stream" {
            let rawId = components.queryItems?.first(where: { $0.name == "fileId" || $0.name == "id" })?.value ?? ""
            guard !rawId.isEmpty else { return nil }
            let isIso = rawId.lowercased().hasSuffix(".iso")
            let fileId = isIso ? String(rawId.dropLast(4)) : rawId
            return fileId.isEmpty ? nil : .stream(fileId: fileId, isIso: isIso)
        }

        if path.hasPrefix("/stream/") {
            let rawName = String(path.dropFirst("/stream/".count))
            let decoded = rawName.removingPercentEncoding ?? rawName
            guard !decoded.isEmpty, !decoded.contains("/") else { return nil }
            let isIso = decoded.lowercased().hasSuffix(".iso")
            let fileId = isIso ? String(decoded.dropLast(4)) : decoded
            return fileId.isEmpty ? nil : .stream(fileId: fileId, isIso: isIso)
        }

        return nil
    }

    private func handleCachedStreamRequest(fileId: String, rangeSpec: ParsedRangeSpec) {
        let contentType = contentTypeOverride ?? "video/x-matroska"
        Task { [weak self] in
            guard let self else { return }
            do {
                let totalSize = try await LocalStreamProxy.shared.ensureTotalSize(fileId: fileId)
                guard let byteRange = resolveByteRange(rangeSpec, totalSize: totalSize) else {
                    self.queue.async { self.sendRangeNotSatisfiable(totalSize: totalSize) }
                    return
                }
                let length = byteRange.end - byteRange.start + 1
                if self.requestMethod == "HEAD" {
                    let header = Self.makeBinaryHeader(
                        statusCode: byteRange.isPartial ? 206 : 200,
                        contentType: contentType,
                        contentLength: length,
                        contentRange: byteRange.isPartial ? "bytes \(byteRange.start)-\(byteRange.end)/\(totalSize)" : nil
                    )
                    LocalStreamProxy.shared.publishStatus("Drive HEAD (\(ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)))")
                    self.queue.async { self.sendHeaderAndClose(header) }
                    return
                }
                let data = try await LocalStreamProxy.shared.readIsoBytes(
                    fileId: fileId,
                    offset: byteRange.start,
                    length: Int(length)
                )
                let header = Self.makeBinaryHeader(
                    statusCode: byteRange.isPartial ? 206 : 200,
                    contentType: contentType,
                    contentLength: Int64(data.count),
                    contentRange: byteRange.isPartial ? "bytes \(byteRange.start)-\(byteRange.start + Int64(data.count) - 1)/\(totalSize)" : nil
                )
                self.queue.async {
                    var payload = Data(header.utf8)
                    payload.append(data)
                    self.sendCompleteAndClose(payload)
                }
            } catch {
                LocalStreamProxy.shared.publishStatus("Cache stream error: \(error.localizedDescription)")
                self.queue.async { self.sendSimpleError(status: 502, message: "Upstream Error") }
            }
        }
    }

    private func handleVirtualPgcVob(fileId: String, vtsNumber: Int, pgcIndex: Int, rangeSpec: ParsedRangeSpec) {
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let resolved = try await LocalStreamProxy.shared.resolvePgcStreamSegments(
                    fileId: fileId,
                    vtsNumber: vtsNumber,
                    pgcIndex: pgcIndex
                ) else {
                    self.queue.async { self.sendSimpleError(status: 404, message: "PGC Not Found") }
                    return
                }
                let label = "VTS \(String(format: "%02d", vtsNumber)) PGC \(pgcIndex)"
                try await self.serveVirtualSegments(
                    fileId: fileId,
                    segments: resolved.segments,
                    totalBytes: resolved.totalBytes,
                    rangeSpec: rangeSpec,
                    label: label
                )
            } catch {
                LocalStreamProxy.shared.publishStatus("PGC VOB error: \(error.localizedDescription)")
                self.queue.async { self.sendSimpleError(status: 502, message: "PGC VOB Error") }
            }
        }
    }

    private func handleVirtualMenuVob(fileId: String, vtsNumber: Int, menuPgcIndex: Int, rangeSpec: ParsedRangeSpec) {
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let resolved = try await LocalStreamProxy.shared.resolveMenuStreamSegments(
                    fileId: fileId,
                    vtsNumber: vtsNumber,
                    menuPgcIndex: menuPgcIndex
                ) else {
                    self.queue.async { self.sendSimpleError(status: 404, message: "Menu Not Found") }
                    return
                }
                let label = vtsNumber == 0 ? "VMG Menu \(menuPgcIndex)" : "VTS \(String(format: "%02d", vtsNumber)) Menu \(menuPgcIndex)"
                try await self.serveVirtualSegments(
                    fileId: fileId,
                    segments: resolved.segments,
                    totalBytes: resolved.totalBytes,
                    rangeSpec: rangeSpec,
                    label: label
                )
            } catch {
                LocalStreamProxy.shared.publishStatus("Menu VOB error: \(error.localizedDescription)")
                self.queue.async { self.sendSimpleError(status: 502, message: "Menu VOB Error") }
            }
        }
    }

    private func handleVirtualVob(fileId: String, vtsNumber: Int, rangeSpec: ParsedRangeSpec) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let titles = try await LocalStreamProxy.shared.scanIsoTitles(fileId: fileId, includeSmall: true)
                guard let title = titles.first(where: { $0.vtsNumber == vtsNumber }), title.totalBytes > 0 else {
                    self.queue.async { self.sendSimpleError(status: 404, message: "VOB Title Not Found") }
                    return
                }
                try await self.serveVirtualSegments(
                    fileId: fileId,
                    segments: title.segments,
                    totalBytes: title.totalBytes,
                    rangeSpec: rangeSpec,
                    label: "DVD \(title.displayName)"
                )
            } catch {
                LocalStreamProxy.shared.publishStatus("Virtual VOB error: \(error.localizedDescription)")
                self.queue.async { self.sendSimpleError(status: 502, message: "VOB Error") }
            }
        }
    }

    private func serveVirtualSegments(
        fileId: String,
        segments: [IsoVobSegment],
        totalBytes: Int64,
        rangeSpec: ParsedRangeSpec,
        label: String
    ) async throws {
        guard let byteRange = resolveByteRange(rangeSpec, totalSize: totalBytes) else {
            self.queue.async { self.sendRangeNotSatisfiable(totalSize: totalBytes) }
            return
        }
        let length = byteRange.end - byteRange.start + 1
        let header = Self.makeBinaryHeader(
            statusCode: byteRange.isPartial ? 206 : 200,
            contentType: "video/mpeg",
            contentLength: length,
            contentRange: byteRange.isPartial ? "bytes \(byteRange.start)-\(byteRange.end)/\(totalBytes)" : nil
        )
        let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)

        if self.requestMethod == "HEAD" {
            LocalStreamProxy.shared.publishStatus("\(label) HEAD (\(sizeText))")
            self.queue.async { self.sendHeaderAndClose(header) }
            return
        }

        let slices = Self.mapSegments(segments, start: byteRange.start, end: byteRange.end)
        guard !slices.isEmpty else {
            self.queue.async { self.sendSimpleError(status: 416, message: "Empty Range") }
            return
        }

        if length <= LocalStreamProxy.maxCacheServeRange {
            var payload = Data(header.utf8)
            for slice in slices {
                let chunk = try await LocalStreamProxy.shared.readIsoBytes(
                    fileId: fileId,
                    offset: slice.start,
                    length: Int(slice.end - slice.start + 1)
                )
                payload.append(chunk)
            }
            self.queue.async { self.sendCompleteAndClose(payload) }
            return
        }

        let token = try await AuthManager.shared.validAccessToken()
        self.queue.async {
            guard !self.isClosed else { return }
            LocalStreamProxy.shared.publishStatus("Streaming \(label) (\(sizeText))")
            self.streamingSlices = true
            self.pendingSlices = slices
            self.connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.teardown()
                }
            })
            self.launchNextSlice(accessToken: token)
        }
    }

    private static func mapSegments(_ segments: [IsoVobSegment], start: Int64, end: Int64) -> [(start: Int64, end: Int64)] {
        var result: [(start: Int64, end: Int64)] = []
        var cursor: Int64 = 0
        for seg in segments {
            let segStart = cursor
            let segEnd = cursor + seg.byteLength - 1
            cursor += seg.byteLength
            if segEnd < start { continue }
            if segStart > end { break }
            let localStart = max(start, segStart) - segStart
            let localEnd = min(end, segEnd) - segStart
            result.append((seg.byteOffset + localStart, seg.byteOffset + localEnd))
        }
        return result
    }

    private func launchNextSlice(accessToken: String) {
        guard !isClosed else { return }
        guard !pendingSlices.isEmpty else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.teardown()
            })
            return
        }
        let next = pendingSlices.removeFirst()
        didRetryAuth = false
        effectiveRangeHeader = "bytes=\(next.start)-\(next.end)"
        launchDriveStream(accessToken: accessToken)
    }

    private func startUpstreamRequest(forceRefresh: Bool) {
        guard !isClosed else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let token = forceRefresh
                    ? try await AuthManager.shared.refreshAccessToken()
                    : try await AuthManager.shared.validAccessToken()
                self.queue.async {
                    self.launchDriveStream(accessToken: token)
                }
            } catch {
                LocalStreamProxy.shared.publishStatus("OAuth token error: \(error.localizedDescription)")
                self.queue.async {
                    self.sendSimpleError(status: 401, message: "OAuth Error")
                }
            }
        }
    }

    private func launchDriveStream(accessToken: String) {
        guard !isClosed else { return }
        guard let url = URL(
            string: "https://www.googleapis.com/drive/v3/files/\(targetFileId)?alt=media&acknowledgeAbuse=true&supportsAllDrives=true"
        ) else {
            sendSimpleError(status: 400, message: "Invalid File ID")
            return
        }

        currentAccessToken = accessToken

        var request = URLRequest(url: url)
        request.httpMethod = requestMethod == "HEAD" ? "HEAD" : "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(effectiveRangeHeader, forHTTPHeaderField: "Range")

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 0
        config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]

        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1

        let session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        self.urlSession = session

        if !streamingSlices {
            LocalStreamProxy.shared.publishStatus("Connecting Drive (\(effectiveRangeHeader))…")
        }
        let task = session.dataTask(with: request)
        self.activeTask = task
        task.resume()
    }

    // MARK: - URLSessionTaskDelegate & URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if let host = redirected.url?.host?.lowercased(),
           host.hasSuffix("googleapis.com") || host.hasSuffix("googleusercontent.com") {
            redirected.setValue("Bearer \(currentAccessToken)", forHTTPHeaderField: "Authorization")
        }
        redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        redirected.setValue(effectiveRangeHeader, forHTTPHeaderField: "Range")
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard !isClosed, let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            teardown()
            return
        }

        if http.statusCode == 401 && !didRetryAuth {
            didRetryAuth = true
            completionHandler(.cancel)
            urlSession?.invalidateAndCancel()
            urlSession = nil
            activeTask = nil
            startUpstreamRequest(forceRefresh: true)
            return
        }

        let contentRange = http.value(forHTTPHeaderField: "Content-Range")
        if let total = parseTotalFromContentRange(contentRange) {
            LocalStreamProxy.shared.recordFileSize(fileId: targetFileId, totalSize: total)
        } else if http.statusCode == 200,
                  let len = Int64(http.value(forHTTPHeaderField: "Content-Length") ?? "") {
            LocalStreamProxy.shared.recordFileSize(fileId: targetFileId, totalSize: len)
        }

        if streamingSlices {
            guard http.statusCode == 200 || http.statusCode == 206 else {
                completionHandler(.cancel)
                teardown()
                return
            }
            completionHandler(.allow)
            return
        }

        let contentType = contentTypeOverride
            ?? http.value(forHTTPHeaderField: "Content-Type")
            ?? "video/x-matroska"
        let contentLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        let sizeLabel: String
        if let bytes = contentLength, bytes > 0 {
            sizeLabel = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        } else {
            sizeLabel = "unknown size"
        }

        let headerText = Self.makeBinaryHeader(
            statusCode: http.statusCode,
            contentType: contentType,
            contentLength: contentLength,
            contentRange: contentRange
        )

        LocalStreamProxy.shared.publishStatus(
            "\(isIsoRequest ? "ISO" : "Drive") HTTP \(http.statusCode) (Range \(effectiveRangeHeader)) — \(sizeLabel)"
        )

        connection.send(content: Data(headerText.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil {
                dataTask.cancel()
                self?.teardown()
            }
        })

        completionHandler(requestMethod == "HEAD" ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isClosed, requestMethod != "HEAD", !data.isEmpty else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil {
                dataTask.cancel()
                self?.teardown()
            }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !isClosed else { return }
        if didRetryAuth && activeTask !== task {
            return
        }
        if streamingSlices && error == nil && !pendingSlices.isEmpty {
            urlSession?.finishTasksAndInvalidate()
            urlSession = nil
            activeTask = nil
            launchNextSlice(accessToken: currentAccessToken)
            return
        }
        if let error = error as NSError?, error.code != NSURLErrorCancelled {
            LocalStreamProxy.shared.publishStatus("Drive stream error: \(error.localizedDescription)")
        }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.teardown()
        })
    }

    // MARK: - HTTP Response Helpers

    private static func makeBinaryHeader(
        statusCode: Int,
        contentType: String,
        contentLength: Int64?,
        contentRange: String?
    ) -> String {
        let reason: String
        if statusCode == 206 {
            reason = "Partial Content"
        } else if statusCode == 200 {
            reason = "OK"
        } else {
            reason = HTTPURLResponse.localizedString(forStatusCode: statusCode).capitalized
        }
        var lines = [
            "HTTP/1.1 \(statusCode) \(reason)",
            "Content-Type: \(contentType)",
            "Accept-Ranges: bytes"
        ]
        if let contentLength, contentLength >= 0 {
            lines.append("Content-Length: \(contentLength)")
        }
        if let contentRange, !contentRange.isEmpty {
            lines.append("Content-Range: \(contentRange)")
        }
        lines.append("Connection: close")
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    private func sendHeaderAndClose(_ header: String) {
        sendCompleteAndClose(Data(header.utf8))
    }

    private func sendCompleteAndClose(_ payload: Data) {
        guard !isClosed else { return }
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.teardown()
        })
    }

    private func sendRangeNotSatisfiable(totalSize: Int64) {
        let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nAccept-Ranges: bytes\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        sendHeaderAndClose(header)
    }

    private func sendSimpleError(status: Int, message: String) {
        guard !isClosed else { return }
        let body = Data(message.utf8)
        let response = "HTTP/1.1 \(status) \(message)\r\nContent-Length: \(body.count)\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n"
        var payload = Data(response.utf8)
        payload.append(body)
        sendCompleteAndClose(payload)
    }

    private func teardown() {
        guard !isClosed else { return }
        isClosed = true
        activeTask?.cancel()
        activeTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        connection.cancel()
        onFinished(self)
    }
}

// MARK: - Pure-Swift ISO 9660 / UDF 1.02 VIDEO_TS Title Reader

private enum IsoReaderError: LocalizedError {
    case invalidURL
    case invalidSize
    case cancelled
    case httpError(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid Drive URL."
        case .invalidSize: return "Could not determine ISO size."
        case .cancelled: return "ISO read cancelled."
        case .httpError(let code): return "Drive HTTP \(code) while reading ISO."
        }
    }
}

private struct IsoDiscStructure {
    let titles: [IsoTitleSet]
    let ifosByVts: [Int: [IsoVobSegment]]
    let menuVobsByVts: [Int: [IsoVobSegment]]
    let vmgIfo: [IsoVobSegment]
    let vmgMenuVob: [IsoVobSegment]
}

private struct IsoDiscReader {
    private static let sectorSize: Int64 = 2048
    private static let vtsRegex = try! NSRegularExpression(pattern: #"^VTS_(\d{2})_([1-9]\d*)\.VOB$"#, options: [.caseInsensitive])
    private static let ifoRegex = try! NSRegularExpression(pattern: #"^VTS_(\d{2})_0\.IFO$"#, options: [.caseInsensitive])
    private static let menuVobRegex = try! NSRegularExpression(pattern: #"^VTS_(\d{2})_0\.VOB$"#, options: [.caseInsensitive])

    let totalSize: Int64
    let readBytes: (_ offset: Int64, _ length: Int) async throws -> Data

    func scanStructure() async throws -> IsoDiscStructure {
        if let udf = try? await scanUDF(), !udf.titles.isEmpty {
            return udf
        }
        if let iso = try? await scanISO9660(), !iso.titles.isEmpty {
            return iso
        }
        return IsoDiscStructure(titles: [], ifosByVts: [:], menuVobsByVts: [:], vmgIfo: [], vmgMenuVob: [])
    }

    // MARK: - UDF 1.02 Reader (AVDP at sector 256 / offset 524288)

    private struct UdfLongAd {
        let len: Int64
        let extType: Int
        let block: UInt32
        let partRef: UInt16
    }

    private struct UdfFileEntry {
        let fileType: UInt8
        let infoLength: Int64
        let extents: [(offset: Int64, length: Int64)]
    }

    private func scanUDF() async throws -> IsoDiscStructure {
        let empty = IsoDiscStructure(titles: [], ifosByVts: [:], menuVobsByVts: [:], vmgIfo: [], vmgMenuVob: [])
        let avdpCandidates: [Int64] = [
            256 * Self.sectorSize,
            max(totalSize - Self.sectorSize, 0),
            max(totalSize - 257 * Self.sectorSize, 0)
        ]

        var mvdsLoc: UInt32?
        var mvdsLen: UInt32 = 0
        for pos in avdpCandidates where pos + 32 <= totalSize {
            let avdp = try await readBytes(pos, Int(Self.sectorSize))
            guard avdp.count >= 24, readU16LE(avdp, 0) == 2 else { continue }
            let len = readU32LE(avdp, 16)
            let loc = readU32LE(avdp, 20)
            if len > 0 && loc > 0 {
                mvdsLoc = loc
                mvdsLen = len
                break
            }
        }
        guard let vdsStart = mvdsLoc else { return empty }

        let sectorCount = min(max(Int((Int64(mvdsLen) + Self.sectorSize - 1) / Self.sectorSize), 1), 64)
        var partitions: [UInt16: Int64] = [:]
        var partMapRefToNumber: [UInt16: UInt16] = [:]
        var blockSize: Int64 = Self.sectorSize
        var fsdAd: UdfLongAd?

        for i in 0..<sectorCount {
            let secOff = Int64(vdsStart) * Self.sectorSize + Int64(i) * Self.sectorSize
            guard secOff + Self.sectorSize <= totalSize else { break }
            let sec = try await readBytes(secOff, Int(Self.sectorSize))
            guard sec.count >= 16 else { break }
            let tagId = readU16LE(sec, 0)
            if tagId == 8 { break } // Terminating Descriptor

            if tagId == 5, sec.count >= 196 {
                // Partition Descriptor
                let partNum = readU16LE(sec, 22)
                let partStart = Int64(readU32LE(sec, 188))
                partitions[partNum] = partStart
            } else if tagId == 6, sec.count >= 440 {
                // Logical Volume Descriptor
                let lbs = Int64(readU32LE(sec, 212))
                if lbs > 0 { blockSize = lbs }
                fsdAd = readLongAd(sec, 248)
                let mapLen = Int(readU32LE(sec, 264))
                let numMaps = Int(readU32LE(sec, 268))
                var mOff = 440
                var refIdx: UInt16 = 0
                while refIdx < numMaps && mOff + 2 <= sec.count && mOff - 440 < mapLen {
                    let mapType = readU8(sec, mOff)
                    let entryLen = Int(readU8(sec, mOff + 1))
                    guard entryLen >= 2 else { break }
                    if mapType == 1 && entryLen >= 6 && mOff + 6 <= sec.count {
                        partMapRefToNumber[refIdx] = readU16LE(sec, mOff + 4)
                    }
                    mOff += entryLen
                    refIdx += 1
                }
            }
        }

        func partitionByteStart(for partRef: UInt16) -> Int64? {
            let partNum = partMapRefToNumber[partRef] ?? partRef
            guard let startSector = partitions[partNum] ?? partitions.values.first else { return nil }
            return startSector * Self.sectorSize
        }

        guard let fsdAd, let fsdPartBase = partitionByteStart(for: fsdAd.partRef) else { return empty }
        let fsdOff = fsdPartBase + Int64(fsdAd.block) * blockSize
        guard fsdOff + 416 <= totalSize else { return empty }
        let fsd = try await readBytes(fsdOff, Int(blockSize))
        guard fsd.count >= 416, readU16LE(fsd, 0) == 256 else { return empty }
        let rootIcb = readLongAd(fsd, 400)

        guard let rootFe = try await readUdfEntry(icb: rootIcb, blockSize: blockSize, partBase: partitionByteStart) else {
            return empty
        }
        let rootEntries = try await readUdfDirectory(dirEntry: rootFe)
        guard let videoTs = rootEntries.first(where: { $0.isDir && $0.name.uppercased() == "VIDEO_TS" }) else {
            return empty
        }
        guard let videoTsFe = try await readUdfEntry(icb: videoTs.icb, blockSize: blockSize, partBase: partitionByteStart) else {
            return empty
        }
        let vtsEntries = try await readUdfDirectory(dirEntry: videoTsFe)

        var collected: [Int: [(part: Int, segments: [IsoVobSegment])]] = [:]
        var ifos: [Int: [IsoVobSegment]] = [:]
        var menuVobs: [Int: [IsoVobSegment]] = [:]
        var vmgIfo: [IsoVobSegment] = []
        var vmgMenuVob: [IsoVobSegment] = []
        for entry in vtsEntries where !entry.isDir {
            let upper = entry.name.uppercased()
            let vobMatch = matchVtsVob(name: upper)
            let ifoVts = matchVtsIfo(name: upper)
            let menuVts = matchVtsMenuVob(name: upper)
            let isVmgIfo = upper == "VIDEO_TS.IFO"
            let isVmgVob = upper == "VIDEO_TS.VOB"
            guard vobMatch != nil || ifoVts != nil || menuVts != nil || isVmgIfo || isVmgVob else { continue }
            guard let fileFe = try await readUdfEntry(icb: entry.icb, blockSize: blockSize, partBase: partitionByteStart) else {
                continue
            }
            let segs = fileFe.extents.map { IsoVobSegment(fileName: upper, byteOffset: $0.offset, byteLength: $0.length) }
            guard !segs.isEmpty else { continue }
            if let vobMatch {
                collected[vobMatch.vts, default: []].append((vobMatch.part, segs))
            } else if let ifoVts {
                ifos[ifoVts] = segs
            } else if let menuVts {
                menuVobs[menuVts] = segs
            } else if isVmgIfo {
                vmgIfo = segs
            } else if isVmgVob {
                vmgMenuVob = segs
            }
        }
        return IsoDiscStructure(
            titles: buildTitleSets(from: collected),
            ifosByVts: ifos,
            menuVobsByVts: menuVobs,
            vmgIfo: vmgIfo,
            vmgMenuVob: vmgMenuVob
        )
    }

    private func readUdfEntry(
        icb: UdfLongAd,
        blockSize: Int64,
        partBase: (UInt16) -> Int64?
    ) async throws -> UdfFileEntry? {
        guard let base = partBase(icb.partRef) else { return nil }
        let feOff = base + Int64(icb.block) * blockSize
        guard feOff + 176 <= totalSize else { return nil }
        let fe = try await readBytes(feOff, Int(blockSize))
        guard fe.count >= 176 else { return nil }
        let tagId = readU16LE(fe, 0)
        guard tagId == 261 || tagId == 266 else { return nil }

        let fileType = readU8(fe, 27)
        let icbFlags = readU16LE(fe, 34)
        let adType = Int(icbFlags & 0x07)
        let infoLength = Int64(bitPattern: readU64LE(fe, 56))
        let lEaOff = (tagId == 266) ? 208 : 168
        let lAdOff = (tagId == 266) ? 212 : 172
        let baseAdOff = (tagId == 266) ? 216 : 176
        guard fe.count >= baseAdOff else { return nil }

        let lEa = Int(readU32LE(fe, lEaOff))
        let lAd = Int(readU32LE(fe, lAdOff))
        let adStart = baseAdOff + lEa
        guard adStart <= fe.count, adStart + lAd <= fe.count else { return nil }

        var extents: [(offset: Int64, length: Int64)] = []
        if adType == 3 {
            // Embedded inline data inside FE
            let inlineOff = feOff + Int64(adStart)
            extents.append((inlineOff, min(Int64(lAd), infoLength)))
        } else {
            var remaining = infoLength
            var pos = adStart
            var endPos = adStart + lAd
            var currentBuf = fe
            var hops = 0
            while hops < 16 && remaining > 0 {
                var continued = false
                if adType == 0 {
                    while pos + 8 <= endPos && remaining > 0 {
                        let rawLen = readU32LE(currentBuf, pos)
                        let extType = Int((rawLen >> 30) & 0x03)
                        let extLen = Int64(rawLen & 0x3FFF_FFFF)
                        let loc = readU32LE(currentBuf, pos + 4)
                        pos += 8
                        guard extLen > 0 else { break }
                        if extType == 3 {
                            let nextOff = base + Int64(loc) * blockSize
                            guard nextOff + extLen <= totalSize else { break }
                            let nextBuf = try await readBytes(nextOff, Int(min(extLen, 65_536)))
                            currentBuf = nextBuf
                            pos = 0
                            endPos = nextBuf.count
                            hops += 1
                            continued = true
                            break
                        }
                        if extType == 0 {
                            let clamped = min(extLen, remaining)
                            extents.append((base + Int64(loc) * blockSize, clamped))
                            remaining -= clamped
                        }
                    }
                } else if adType == 1 {
                    while pos + 16 <= endPos && remaining > 0 {
                        let ad = readLongAd(currentBuf, pos)
                        pos += 16
                        guard ad.len > 0 else { break }
                        guard let adBase = partBase(ad.partRef) else { continue }
                        if ad.extType == 3 {
                            let nextOff = adBase + Int64(ad.block) * blockSize
                            guard nextOff + ad.len <= totalSize else { break }
                            let nextBuf = try await readBytes(nextOff, Int(min(ad.len, 65_536)))
                            currentBuf = nextBuf
                            pos = 0
                            endPos = nextBuf.count
                            hops += 1
                            continued = true
                            break
                        }
                        if ad.extType == 0 {
                            let clamped = min(ad.len, remaining)
                            extents.append((adBase + Int64(ad.block) * blockSize, clamped))
                            remaining -= clamped
                        }
                    }
                } else if adType == 2 {
                    while pos + 20 <= endPos && remaining > 0 {
                        let rawLen = readU32LE(currentBuf, pos)
                        let extType = Int((rawLen >> 30) & 0x03)
                        let extLen = Int64(rawLen & 0x3FFF_FFFF)
                        let loc = readU32LE(currentBuf, pos + 12)
                        let pRef = readU16LE(currentBuf, pos + 16)
                        pos += 20
                        guard extLen > 0 else { break }
                        if extType == 0, let adBase = partBase(pRef) {
                            let clamped = min(extLen, remaining)
                            extents.append((adBase + Int64(loc) * blockSize, clamped))
                            remaining -= clamped
                        }
                    }
                }
                if !continued { break }
            }
        }

        return UdfFileEntry(fileType: fileType, infoLength: infoLength, extents: extents)
    }

    private func readUdfDirectory(dirEntry: UdfFileEntry) async throws -> [(name: String, isDir: Bool, icb: UdfLongAd)] {
        guard dirEntry.infoLength > 0, dirEntry.infoLength <= 4 * 1024 * 1024 else { return [] }
        var buf = Data()
        buf.reserveCapacity(Int(dirEntry.infoLength))
        for ext in dirEntry.extents {
            let chunk = try await readBytes(ext.offset, Int(ext.length))
            buf.append(chunk)
        }

        var entries: [(name: String, isDir: Bool, icb: UdfLongAd)] = []
        var pos = 0
        while pos + 38 <= buf.count {
            guard readU16LE(buf, pos) == 257 else { break } // FID
            let chars = readU8(buf, pos + 18)
            let lFi = Int(readU8(buf, pos + 19))
            let icb = readLongAd(buf, pos + 20)
            let lIu = Int(readU16LE(buf, pos + 36))
            let fiStart = pos + 38 + lIu
            let fidLen = (38 + lIu + lFi + 3) & ~3
            guard fidLen > 0, fiStart + lFi <= buf.count else { break }

            let isDeleted = (chars & 0x04) != 0
            let isParent = (chars & 0x08) != 0
            let isDir = (chars & 0x02) != 0
            if !isDeleted && !isParent && lFi > 0 {
                let name = decodeUdfDString(buf, offset: fiStart, length: lFi)
                if !name.isEmpty {
                    entries.append((name, isDir, icb))
                }
            }
            pos += fidLen
        }
        return entries
    }

    private func decodeUdfDString(_ data: Data, offset: Int, length: Int) -> String {
        guard length >= 2 else { return "" }
        let compId = readU8(data, offset)
        let startIdx = data.startIndex + offset + 1
        let endIdx = data.startIndex + offset + length
        let slice = data[startIdx..<endIdx]
        if compId == 8 {
            return String(bytes: slice, encoding: .isoLatin1) ?? ""
        } else if compId == 16 {
            return String(bytes: slice, encoding: .utf16BigEndian) ?? ""
        }
        return ""
    }

    private func readLongAd(_ data: Data, _ offset: Int) -> UdfLongAd {
        let rawLen = readU32LE(data, offset)
        return UdfLongAd(
            len: Int64(rawLen & 0x3FFF_FFFF),
            extType: Int((rawLen >> 30) & 0x03),
            block: readU32LE(data, offset + 4),
            partRef: readU16LE(data, offset + 8)
        )
    }

    // MARK: - ISO 9660 Fallback Reader (PVD at sector 16 / offset 32768)

    private func scanISO9660() async throws -> IsoDiscStructure {
        let empty = IsoDiscStructure(titles: [], ifosByVts: [:], menuVobsByVts: [:], vmgIfo: [], vmgMenuVob: [])
        let pvdOff = 16 * Self.sectorSize
        guard pvdOff + Self.sectorSize <= totalSize else { return empty }
        let pvd = try await readBytes(pvdOff, Int(Self.sectorSize))
        guard pvd.count >= 190,
              readU8(pvd, 0) == 1,
              readU8(pvd, 1) == 0x43, // 'C'
              readU8(pvd, 2) == 0x44, // 'D'
              readU8(pvd, 3) == 0x30, // '0'
              readU8(pvd, 4) == 0x30, // '0'
              readU8(pvd, 5) == 0x31  // '1'
        else { return empty }

        let blockSize = max(Int64(readU16LE(pvd, 128)), Self.sectorSize)
        let rootLba = Int64(readU32LE(pvd, 156 + 2))
        let rootLen = Int64(readU32LE(pvd, 156 + 10))
        guard rootLen > 0, rootLen <= 4 * 1024 * 1024 else { return empty }

        let rootEntries = try await readIsoDirectory(lba: rootLba, length: rootLen, blockSize: blockSize)
        guard let videoTs = rootEntries.first(where: { $0.isDir && $0.name.uppercased() == "VIDEO_TS" }) else {
            return empty
        }

        let vtsEntries = try await readIsoDirectory(lba: videoTs.lba, length: videoTs.length, blockSize: blockSize)
        var byFileName: [String: [IsoVobSegment]] = [:]
        for entry in vtsEntries where !entry.isDir {
            let upper = entry.name.uppercased()
            byFileName[upper, default: []].append(
                IsoVobSegment(
                    fileName: upper,
                    byteOffset: entry.lba * blockSize,
                    byteLength: entry.length
                )
            )
        }

        var collected: [Int: [(part: Int, segments: [IsoVobSegment])]] = [:]
        var ifos: [Int: [IsoVobSegment]] = [:]
        var menuVobs: [Int: [IsoVobSegment]] = [:]
        var vmgIfo: [IsoVobSegment] = []
        var vmgMenuVob: [IsoVobSegment] = []
        for (upperName, segs) in byFileName {
            if let parsed = matchVtsVob(name: upperName) {
                collected[parsed.vts, default: []].append((parsed.part, segs))
            } else if let ifoVts = matchVtsIfo(name: upperName) {
                ifos[ifoVts] = segs
            } else if let menuVts = matchVtsMenuVob(name: upperName) {
                menuVobs[menuVts] = segs
            } else if upperName == "VIDEO_TS.IFO" {
                vmgIfo = segs
            } else if upperName == "VIDEO_TS.VOB" {
                vmgMenuVob = segs
            }
        }
        return IsoDiscStructure(
            titles: buildTitleSets(from: collected),
            ifosByVts: ifos,
            menuVobsByVts: menuVobs,
            vmgIfo: vmgIfo,
            vmgMenuVob: vmgMenuVob
        )
    }

    private func readIsoDirectory(lba: Int64, length: Int64, blockSize: Int64) async throws -> [(name: String, lba: Int64, length: Int64, isDir: Bool)] {
        let off = lba * blockSize
        guard off >= 0, off + length <= totalSize else { return [] }
        let buf = try await readBytes(off, Int(length))
        var result: [(name: String, lba: Int64, length: Int64, isDir: Bool)] = []
        var pos = 0
        let bs = Int(blockSize)

        while pos < buf.count {
            let recLen = Int(readU8(buf, pos))
            if recLen == 0 {
                let nextSector = ((pos / bs) + 1) * bs
                if nextSector <= pos { break }
                pos = nextSector
                continue
            }
            guard pos + recLen <= buf.count, recLen >= 34 else { break }
            let extentLba = Int64(readU32LE(buf, pos + 2))
            let extentLen = Int64(readU32LE(buf, pos + 10))
            let flags = readU8(buf, pos + 25)
            let nameLen = Int(readU8(buf, pos + 32))
            if nameLen > 0 && pos + 33 + nameLen <= buf.count {
                let startIdx = buf.startIndex + pos + 33
                let endIdx = startIdx + nameLen
                let rawName = String(bytes: buf[startIdx..<endIdx], encoding: .isoLatin1) ?? ""
                let cleanName = rawName.components(separatedBy: ";").first ?? rawName
                if cleanName != "\u{00}" && cleanName != "\u{01}" {
                    result.append((cleanName, extentLba, extentLen, (flags & 0x02) != 0))
                }
            }
            pos += recLen
        }
        return result
    }

    // MARK: - Title Grouping & Safe LE Readers

    private func matchVtsVob(name: String) -> (vts: Int, part: Int)? {
        let ns = name as NSString
        guard let match = Self.vtsRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 3,
              let vts = Int(ns.substring(with: match.range(at: 1))),
              let part = Int(ns.substring(with: match.range(at: 2))) else {
            return nil
        }
        return (vts, part)
    }

    private func matchVtsIfo(name: String) -> Int? {
        let ns = name as NSString
        guard let match = Self.ifoRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        return Int(ns.substring(with: match.range(at: 1)))
    }

    private func matchVtsMenuVob(name: String) -> Int? {
        let ns = name as NSString
        guard let match = Self.menuVobRegex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        return Int(ns.substring(with: match.range(at: 1)))
    }

    private func buildTitleSets(from grouped: [Int: [(part: Int, segments: [IsoVobSegment])]]) -> [IsoTitleSet] {
        grouped.keys.sorted().compactMap { vtsNum in
            guard let items = grouped[vtsNum] else { return nil }
            let orderedSegments = items.sorted { $0.part < $1.part }.flatMap(\.segments)
            let totalBytes = orderedSegments.reduce(Int64(0)) { $0 + $1.byteLength }
            guard totalBytes > 0 else { return nil }
            return IsoTitleSet(vtsNumber: vtsNum, segments: orderedSegments, totalBytes: totalBytes)
        }
    }

    private func readU8(_ data: Data, _ offset: Int) -> UInt8 {
        data[data.startIndex + offset]
    }

    private func readU16LE(_ data: Data, _ offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private func readU32LE(_ data: Data, _ offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private func readU64LE(_ data: Data, _ offset: Int) -> UInt64 {
        UInt64(readU32LE(data, offset)) | (UInt64(readU32LE(data, offset + 4)) << 32)
    }
}
