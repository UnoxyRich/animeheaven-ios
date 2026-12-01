import Foundation

/// Sparse 1 MB chunk cache on disk keyed by shared episode key (`ep:<episodeKey>:<contentLength>`).
/// Supports two-tier eviction protection (Tier A hot-start/resume/Watch-Next windows up to 50%
/// budget vs Tier B watched streaming history), dynamic 2–8 GB storage scaling with OS headroom floor,
/// O(episode chunks) keyed index lookups, off-actor file I/O so proxy reads are never blocked,
/// and persisted episode byte lengths for 0 ms cold-start cache key lookup.
public actor DiskChunkCache {
    public static let chunkSizeBytes: Int64 = 1024 * 1024
    public static let defaultOsHeadroomBytes: Int64 = 1_536 * 1024 * 1024 // 1.5 GB OS floor
    public static let minSafeCacheBytes: Int64 = 512 * 1024 * 1024
    private static let headroomRecheckStepBytes: Int64 = 64 * 1024 * 1024
    private static let protectedBudgetRatio: Double = 0.50
    private static let lengthsFilename = "episode_lengths.json"
    private static let savedKeysFilename = "saved_keys.json"
    private static let v2MarkerFilename = ".cache_v2"

    private struct ChunkEntry: Sendable {
        let url: URL
        let size: Int64
        var touchedAt: TimeInterval
        let cacheKeyHash: String
        let offset: Int64
    }

    public let rootDirectory: URL
    public let savedDirectory: URL?
    public private(set) var maxCacheBytes: Int64
    private var explicitBudget: Int64?
    private var currentLimit: VideoCacheLimit
    private var isWarm = false
    private var totalCachedBytes: Int64 = 0
    private var totalSavedBytes: Int64 = 0
    private var bytesWrittenSinceHeadroomCheck: Int64 = 0
    private var clearGeneration: UInt64 = 0
    private var chunkFiles: [String: ChunkEntry] = [:]
    private var chunkIdsByKeyHash: [String: Set<String>] = [:]
    private var savedChunkFiles: [String: ChunkEntry] = [:]
    private var savedChunkIdsByKeyHash: [String: Set<String>] = [:]
    private var savedCacheKeys = Set<String>()
    private var protectedChunkIds = Set<String>()
    private var protectedChunkIdsByKeyHash: [String: Set<String>] = [:]
    private var protectedBytes: Int64 = 0
    private var episodeLengths: [String: Int64] = [:]

    public init(
        rootDirectory: URL,
        savedDirectory: URL? = nil,
        maxCacheBytes: Int64? = nil,
        initialLimit: VideoCacheLimit = .auto
    ) {
        self.rootDirectory = rootDirectory
        self.savedDirectory = savedDirectory
        self.explicitBudget = maxCacheBytes
        self.currentLimit = initialLimit
        self.maxCacheBytes = maxCacheBytes ?? (2 * 1024 * 1024 * 1024)
    }

    public func warmUp() {
        guard !isWarm else { return }
        var directory = rootDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)

        Self.migrateV1IfNeeded(in: directory)

        let scanned = Self.scanExistingChunks(in: directory)
        self.chunkFiles = scanned.entries
        self.chunkIdsByKeyHash = scanned.idsByHash
        self.totalCachedBytes = scanned.totalBytes
        if explicitBudget == nil {
            maxCacheBytes = Self.calculateVideoCacheMaxBytes(
                usableSpaceBytes: Self.availableDiskBytes(at: directory),
                existingCacheBytes: scanned.totalBytes,
                limit: currentLimit
            )
        }
        self.episodeLengths = Self.loadEpisodeLengths(in: directory)
        if var savedDir = savedDirectory {
            try? FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
            var savedValues = URLResourceValues()
            savedValues.isExcludedFromBackup = true
            try? savedDir.setResourceValues(savedValues)
            self.savedCacheKeys = Self.loadSavedKeys(in: savedDir)
            let savedScanned = Self.scanExistingChunks(in: savedDir)
            self.savedChunkFiles = savedScanned.entries
            self.savedChunkIdsByKeyHash = savedScanned.idsByHash
            self.totalSavedBytes = savedScanned.totalBytes
        }
        isWarm = true

        if totalCachedBytes > maxCacheBytes {
            let evicted = collectEvictionTargetsLocked()
            if !evicted.isEmpty {
                Task.detached(priority: .background) {
                    Self.removeFilesSync(evicted)
                }
            }
        }
    }

    public func updateCacheLimit(
        _ limit: VideoCacheLimit,
        usableSpaceBytes: Int64? = nil
    ) async {
        warmUp()
        currentLimit = limit
        explicitBudget = nil
        let usable: Int64
        if let usableSpaceBytes {
            usable = usableSpaceBytes
        } else {
            let dir = rootDirectory
            usable = await Self.runDiskIO(priority: .utility) {
                Self.availableDiskBytes(at: dir)
            }
        }
        maxCacheBytes = Self.calculateVideoCacheMaxBytes(
            usableSpaceBytes: usable,
            existingCacheBytes: totalCachedBytes,
            limit: limit
        )
        let evicted = collectEvictionTargetsLocked()
        if !evicted.isEmpty {
            await Self.removeFilesOffActor(evicted)
        }
    }

    public func currentMaxCacheBytes() -> Int64 {
        warmUp()
        return maxCacheBytes
    }

    public static func buildEpisodeCacheKey(
        episodeKey: String?,
        contentLength: Int64,
        fallbackUrl: String
    ) -> String {
        if let episodeKey, !episodeKey.isEmpty, contentLength >= MirrorHealthTracker.minValidVideoBytes {
            return "ep:\(episodeKey):\(contentLength)"
        }
        return fallbackUrl
    }

    /// Dynamic cache sizing formula with existing-cache pool preservation (fixes self-shrinking)
    /// and a strict OS free-space headroom floor.
    public static func calculateVideoCacheMaxBytes(
        usableSpaceBytes: Int64,
        existingCacheBytes: Int64 = 0,
        limit: VideoCacheLimit = .auto,
        osHeadroomBytes: Int64 = defaultOsHeadroomBytes
    ) -> Int64 {
        let gb: Int64 = 1024 * 1024 * 1024
        let effectivePool = max(0, usableSpaceBytes) + max(0, existingCacheBytes)
        if effectivePool <= osHeadroomBytes {
            return max(128 * 1024 * 1024, min(minSafeCacheBytes, effectivePool / 2))
        }
        let hardSafeMax = max(minSafeCacheBytes, effectivePool - osHeadroomBytes)
        let requested: Int64
        if let fixed = limit.fixedBytes {
            requested = fixed
        } else if effectivePool >= 24 * gb {
            requested = 4 * gb
        } else if effectivePool >= 10 * gb {
            requested = 3 * gb
        } else if effectivePool >= 4 * gb {
            requested = 2 * gb
        } else {
            requested = 1 * gb
        }
        let autoRatioCap = limit == .auto ? (effectivePool * 45) / 100 : hardSafeMax
        return max(256 * 1024 * 1024, min(requested, min(hardSafeMax, autoRatioCap)))
    }

    public static func parseTotalLengthFromHeaders(
        contentRange: String?,
        contentLength: String?,
        statusCode: Int
    ) -> Int64 {
        if let range = contentRange, !range.isEmpty,
           let slash = range.lastIndex(of: "/") {
            let tail = range[range.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let total = Int64(tail), total > 0 {
                return total
            }
        }
        if statusCode == 200, let len = contentLength?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Int64(len), parsed > 0 {
            return parsed
        }
        return -1
    }

    public static func containsMoovBox(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let bytes = [UInt8](data)
        let limit = bytes.count - 4
        var i = 0
        while i <= limit {
            if bytes[i] == 0x6D &&
               bytes[i + 1] == 0x6F &&
               bytes[i + 2] == 0x6F &&
               bytes[i + 3] == 0x76 {
                return true
            }
            i += 1
        }
        return false
    }

    public static func alignChunkStart(_ offset: Int64) -> Int64 {
        max(0, (offset / chunkSizeBytes) * chunkSizeBytes)
    }

    public static func estimateByteOffset(
        positionMs: Int64,
        durationMs: Int64,
        totalLength: Int64
    ) -> Int64 {
        guard positionMs > 0, durationMs > 0, totalLength > 0 else { return 0 }
        let ratio = min(0.99, max(0.0, Double(positionMs) / Double(durationMs)))
        return Int64(Double(totalLength) * ratio)
    }

    public static func resolveByteOffset(
        videoIndex: EpisodeVideoIndex?,
        positionMs: Int64,
        durationMs: Int64,
        totalLength: Int64
    ) -> Int64 {
        guard positionMs > 0, totalLength > 0 else { return 0 }
        if let exact = videoIndex?.resolveByteOffset(targetMs: positionMs) {
            return min(max(0, totalLength - 1), max(0, exact))
        }
        return estimateByteOffset(positionMs: positionMs, durationMs: durationMs, totalLength: totalLength)
    }

    public static func buildInitialWindowChunks(
        totalLength: Int64,
        targetBytes: Int64,
        resumePositionMs: Int64,
        estimatedDurationMs: Int64,
        opEndMs: Int64,
        videoIndex: EpisodeVideoIndex? = nil
    ) -> [Int64] {
        guard totalLength > 0, targetBytes > 0 else { return [] }
        var ordered: [Int64] = []
        var seen = Set<Int64>()

        func appendUnique(_ offset: Int64) {
            if offset >= 0 && offset < totalLength && seen.insert(offset).inserted {
                ordered.append(offset)
            }
        }

        appendUnique(0)

        let chunkCount = max(1, Int((targetBytes + chunkSizeBytes - 1) / chunkSizeBytes))
        let effectiveDur = (videoIndex?.durationMs ?? 0) > 0 ? (videoIndex?.durationMs ?? 0) : estimatedDurationMs

        let exactResume = resumePositionMs > 10_000 ? videoIndex?.resolveByteOffset(targetMs: resumePositionMs) : nil
        let startByte: Int64
        let windowChunks: Int
        if let exactResume {
            let aligned = alignChunkStart(exactResume)
            startByte = (exactResume - aligned < 64 * 1024 && aligned >= chunkSizeBytes) ? (aligned - chunkSizeBytes) : aligned
            windowChunks = chunkCount
        } else if resumePositionMs > 10_000 && effectiveDur > 0 {
            let est = estimateByteOffset(positionMs: resumePositionMs, durationMs: effectiveDur, totalLength: totalLength)
            startByte = alignChunkStart(max(0, est - 2 * chunkSizeBytes))
            windowChunks = chunkCount + 2
        } else {
            startByte = 0
            windowChunks = chunkCount
        }

        for i in 0..<windowChunks {
            appendUnique(startByte + Int64(i) * chunkSizeBytes)
        }

        if opEndMs > 5_000 && effectiveDur > 0 {
            let opByte = resolveByteOffset(videoIndex: videoIndex, positionMs: opEndMs, durationMs: effectiveDur, totalLength: totalLength)
            let opStart = alignChunkStart(opByte)
            for step in 0..<3 {
                appendUnique(opStart + Int64(step) * chunkSizeBytes)
            }
        }

        return ordered
    }

    // MARK: - Persistent Episode Length Index

    public func recordEpisodeLength(episodeKey: String, contentLength: Int64) async {
        guard !episodeKey.isEmpty, contentLength >= MirrorHealthTracker.minValidVideoBytes else { return }
        warmUp()
        if episodeLengths[episodeKey] == contentLength { return }
        episodeLengths[episodeKey] = contentLength
        if episodeLengths.count > 256 {
            let excess = episodeLengths.count - 200
            for key in Array(episodeLengths.keys.prefix(excess)) where key != episodeKey {
                episodeLengths.removeValue(forKey: key)
            }
        }
        let snapshot = episodeLengths
        let dir = rootDirectory
        await Self.runDiskIO(priority: .utility) {
            Self.saveEpisodeLengths(snapshot, in: dir)
        }
    }

    public func knownContentLength(episodeKey: String) -> Int64 {
        warmUp()
        return episodeLengths[episodeKey] ?? -1
    }

    // MARK: - Tier A / Tier B Eviction Protection (O(episode chunks))

    public func markHotWindow(cacheKey: String, offsets: [Int64]) {
        warmUp()
        let hash = Self.fnv1a64Hex(cacheKey)
        for offset in offsets {
            let id = "\(hash)_\(offset)"
            if protectedChunkIds.insert(id).inserted {
                protectedChunkIdsByKeyHash[hash, default: []].insert(id)
                if let entry = chunkFiles[id] {
                    protectedBytes += entry.size
                }
            }
        }
    }

    public func demoteTrailingChunks(cacheKey: String, behindOffset: Int64) {
        guard behindOffset > 0 else { return }
        warmUp()
        let hash = Self.fnv1a64Hex(cacheKey)
        guard var keyProtected = protectedChunkIdsByKeyHash[hash], !keyProtected.isEmpty else { return }
        var toRemove: [String] = []
        for id in keyProtected {
            if let entry = chunkFiles[id], entry.offset + entry.size <= behindOffset {
                toRemove.append(id)
                protectedBytes = max(0, protectedBytes - entry.size)
            }
        }
        guard !toRemove.isEmpty else { return }
        for id in toRemove {
            protectedChunkIds.remove(id)
            keyProtected.remove(id)
        }
        if keyProtected.isEmpty {
            protectedChunkIdsByKeyHash.removeValue(forKey: hash)
        } else {
            protectedChunkIdsByKeyHash[hash] = keyProtected
        }
    }

    public func unpinKey(cacheKey: String) {
        warmUp()
        let hash = Self.fnv1a64Hex(cacheKey)
        guard let keyProtected = protectedChunkIdsByKeyHash.removeValue(forKey: hash), !keyProtected.isEmpty else {
            return
        }
        for id in keyProtected {
            if protectedChunkIds.remove(id) != nil, let entry = chunkFiles[id] {
                protectedBytes = max(0, protectedBytes - entry.size)
            }
        }
    }

    public func protectedSizeBytes() -> Int64 {
        warmUp()
        return protectedBytes
    }

    public func savedSizeBytes() -> Int64 {
        warmUp()
        return totalSavedBytes
    }

    public func isEpisodeSaved(cacheKey: String) -> Bool {
        warmUp()
        return savedCacheKeys.contains(cacheKey)
    }

    /// Promotes an episode's chunks to `savedDirectory` (`Application Support/saved_video`, excluded from
    /// iCloud backup) so it survives OS cache purges and is tracked separately from the LRU `video_cache` budget.
    public func pinSavedEpisode(cacheKey: String) async {
        guard !cacheKey.isEmpty else { return }
        warmUp()
        let inserted = savedCacheKeys.insert(cacheKey).inserted
        guard let savedDir = savedDirectory else {
            let hash = Self.fnv1a64Hex(cacheKey)
            let offsets = (chunkIdsByKeyHash[hash] ?? []).compactMap { chunkFiles[$0]?.offset }
            if !offsets.isEmpty {
                markHotWindow(cacheKey: cacheKey, offsets: offsets)
            }
            return
        }
        if inserted {
            let keysSnapshot = savedCacheKeys
            await Self.runDiskIO(priority: .utility) {
                Self.saveSavedKeys(keysSnapshot, in: savedDir)
            }
        }
        let hash = Self.fnv1a64Hex(cacheKey)
        guard let existingIds = chunkIdsByKeyHash[hash], !existingIds.isEmpty else { return }
        var moves: [(id: String, src: URL, dst: URL, entry: ChunkEntry)] = []
        for id in existingIds {
            if let entry = chunkFiles[id] {
                let dst = savedDir.appendingPathComponent(entry.url.lastPathComponent)
                moves.append((id: id, src: entry.url, dst: dst, entry: entry))
            }
        }
        guard !moves.isEmpty else { return }
        let movesSnapshot = moves
        let movedIds = await Self.runDiskIO(priority: .utility) { () -> [String] in
            let fm = FileManager.default
            var ok: [String] = []
            for item in movesSnapshot {
                if fm.fileExists(atPath: item.dst.path) {
                    try? fm.removeItem(at: item.src)
                    ok.append(item.id)
                } else if (try? fm.moveItem(at: item.src, to: item.dst)) != nil {
                    ok.append(item.id)
                }
            }
            return ok
        }
        let movedSet = Set(movedIds)
        for item in movesSnapshot where movedSet.contains(item.id) {
            if let current = chunkFiles[item.id] {
                removeEntryLocked(id: item.id, entry: current)
                let savedEntry = ChunkEntry(
                    url: item.dst,
                    size: current.size,
                    touchedAt: current.touchedAt,
                    cacheKeyHash: current.cacheKeyHash,
                    offset: current.offset
                )
                savedChunkFiles[item.id] = savedEntry
                savedChunkIdsByKeyHash[hash, default: []].insert(item.id)
                totalSavedBytes += current.size
            }
        }
    }

    public func unpinSavedEpisode(cacheKey: String) async {
        guard !cacheKey.isEmpty else { return }
        warmUp()
        guard savedCacheKeys.remove(cacheKey) != nil else { return }
        guard let savedDir = savedDirectory else {
            unpinKey(cacheKey: cacheKey)
            return
        }
        let keysSnapshot = savedCacheKeys
        await Self.runDiskIO(priority: .utility) {
            Self.saveSavedKeys(keysSnapshot, in: savedDir)
        }
        let hash = Self.fnv1a64Hex(cacheKey)
        guard let savedIds = savedChunkIdsByKeyHash.removeValue(forKey: hash), !savedIds.isEmpty else { return }
        var urlsToRemove: [URL] = []
        for id in savedIds {
            if let entry = savedChunkFiles.removeValue(forKey: id) {
                totalSavedBytes = max(0, totalSavedBytes - entry.size)
                urlsToRemove.append(entry.url)
            }
        }
        if !urlsToRemove.isEmpty {
            await Self.removeFilesOffActor(urlsToRemove)
        }
    }

    // MARK: - Chunk Read / Write (Off-Actor Disk I/O)

    public func hasChunk(cacheKey: String, chunkOffset: Int64) -> Bool {
        warmUp()
        let id = chunkId(cacheKey: cacheKey, chunkOffset: chunkOffset)
        return chunkFiles[id] != nil || savedChunkFiles[id] != nil
    }

    public func missingChunkOffsets(cacheKey: String, offsets: [Int64]) -> [Int64] {
        warmUp()
        let hash = Self.fnv1a64Hex(cacheKey)
        let existingCache = chunkIdsByKeyHash[hash]
        let existingSaved = savedChunkIdsByKeyHash[hash]
        if (existingCache == nil || existingCache?.isEmpty == true) &&
            (existingSaved == nil || existingSaved?.isEmpty == true) {
            return offsets
        }
        var missing: [Int64] = []
        missing.reserveCapacity(min(offsets.count, 32))
        for offset in offsets {
            let id = "\(hash)_\(offset)"
            let inCache = existingCache?.contains(id) == true
            let inSaved = existingSaved?.contains(id) == true
            if !inCache && !inSaved {
                missing.append(offset)
            }
        }
        return missing
    }

    public func readChunk(cacheKey: String, chunkOffset: Int64) async -> Data? {
        warmUp()
        let id = chunkId(cacheKey: cacheKey, chunkOffset: chunkOffset)
        let entry: ChunkEntry
        let isSaved: Bool
        if let cached = chunkFiles[id] {
            entry = cached
            isSaved = false
        } else if let saved = savedChunkFiles[id] {
            entry = saved
            isSaved = true
        } else {
            return nil
        }
        let fileURL = entry.url
        let data = await Self.runDiskIO(priority: .userInitiated) {
            try? Data(contentsOf: fileURL)
        }
        guard let data else {
            if !isSaved, let current = chunkFiles[id], current.url == fileURL {
                removeEntryLocked(id: id, entry: current)
            } else if isSaved, let current = savedChunkFiles[id], current.url == fileURL {
                removeSavedEntryLocked(id: id, entry: current)
            }
            return nil
        }
        if !isSaved, var current = chunkFiles[id] {
            current.touchedAt = Date().timeIntervalSince1970
            chunkFiles[id] = current
        } else if isSaved, var current = savedChunkFiles[id] {
            current.touchedAt = Date().timeIntervalSince1970
            savedChunkFiles[id] = current
        }
        return data
    }

    /// Reads an arbitrary byte slice `[startOffset, startOffset + length)` spanning one or more
    /// cached 1 MB chunks without performing any network I/O.
    public func readRange(cacheKey: String, startOffset: Int64, length: Int) async -> Data? {
        guard startOffset >= 0, length > 0 else { return nil }
        warmUp()
        var out = Data()
        out.reserveCapacity(length)
        var cursor = startOffset
        let end = startOffset + Int64(length)
        while cursor < end {
            let cStart = Self.alignChunkStart(cursor)
            guard let chunk = await readChunk(cacheKey: cacheKey, chunkOffset: cStart) else { return nil }
            let rel = Int(cursor - cStart)
            guard rel < chunk.count else { return nil }
            let take = min(Int(end - cursor), chunk.count - rel)
            out.append(chunk[rel..<(rel + take)])
            cursor += Int64(take)
        }
        return out.count == length ? out : nil
    }

    public func cachedBytesInWindow(cacheKey: String, startOffset: Int64, windowBytes: Int64, totalLength: Int64) -> Int64 {
        guard startOffset >= 0, windowBytes > 0, totalLength > 0 else { return 0 }
        warmUp()
        let hash = Self.fnv1a64Hex(cacheKey)
        let end = min(totalLength, startOffset + windowBytes)
        var cursor = Self.alignChunkStart(startOffset)
        var sum: Int64 = 0
        while cursor < end {
            let id = "\(hash)_\(cursor)"
            if let entry = chunkFiles[id] ?? savedChunkFiles[id] {
                let overlapStart = max(startOffset, cursor)
                let overlapEnd = min(end, cursor + entry.size)
                if overlapEnd > overlapStart {
                    sum += (overlapEnd - overlapStart)
                }
            }
            cursor += Self.chunkSizeBytes
        }
        return sum
    }

    public func writeChunk(cacheKey: String, chunkOffset: Int64, data: Data) async {
        guard !data.isEmpty else { return }
        warmUp()
        let gen = clearGeneration
        let hash = Self.fnv1a64Hex(cacheKey)
        let id = "\(hash)_\(chunkOffset)"
        let writeToSaved = savedCacheKeys.contains(cacheKey) && savedDirectory != nil
        let targetDir = writeToSaved ? savedDirectory! : rootDirectory
        // Each write gets its own path. Eviction and clearAll remove files off-actor, so
        // reusing a chunk's old path could let an older deletion remove a newer write.
        let fileURL = targetDir.appendingPathComponent("\(id)_\(UUID().uuidString).chk")

        let wrote = await Self.runDiskIO(priority: .utility) { () -> Bool in
            do {
                try data.write(to: fileURL, options: .atomic)
                return true
            } catch {
                return false
            }
        }
        guard wrote else { return }

        guard writeToSaved || gen == clearGeneration else {
            await Self.removeFilesOffActor([fileURL])
            return
        }

        let newSize = Int64(data.count)
        if writeToSaved {
            var supersededURL: URL?
            if let existing = savedChunkFiles[id] {
                totalSavedBytes = max(0, totalSavedBytes - existing.size)
                supersededURL = existing.url
            }
            if let oldCached = chunkFiles[id] {
                removeEntryLocked(id: id, entry: oldCached)
                if supersededURL == nil {
                    supersededURL = oldCached.url
                } else {
                    await Self.removeFilesOffActor([oldCached.url])
                }
            }
            savedChunkFiles[id] = ChunkEntry(
                url: fileURL,
                size: newSize,
                touchedAt: Date().timeIntervalSince1970,
                cacheKeyHash: hash,
                offset: chunkOffset
            )
            savedChunkIdsByKeyHash[hash, default: []].insert(id)
            totalSavedBytes += newSize
            if let supersededURL {
                await Self.removeFilesOffActor([supersededURL])
            }
            return
        }
        let isPinned = protectedChunkIds.contains(id)
        var supersededURL: URL?
        if let existing = chunkFiles[id] {
            totalCachedBytes = max(0, totalCachedBytes - existing.size)
            if isPinned { protectedBytes = max(0, protectedBytes - existing.size) }
            supersededURL = existing.url
        }
        chunkFiles[id] = ChunkEntry(
            url: fileURL,
            size: newSize,
            touchedAt: Date().timeIntervalSince1970,
            cacheKeyHash: hash,
            offset: chunkOffset
        )
        chunkIdsByKeyHash[hash, default: []].insert(id)
        totalCachedBytes += newSize
        if isPinned { protectedBytes += newSize }

        bytesWrittenSinceHeadroomCheck += newSize
        if explicitBudget == nil && bytesWrittenSinceHeadroomCheck >= Self.headroomRecheckStepBytes {
            bytesWrittenSinceHeadroomCheck = 0
            let dir = rootDirectory
            let limit = currentLimit
            let usable = await Self.runDiskIO(priority: .utility) {
                Self.availableDiskBytes(at: dir)
            }
            if gen == clearGeneration, explicitBudget == nil, currentLimit == limit {
                maxCacheBytes = Self.calculateVideoCacheMaxBytes(
                    usableSpaceBytes: usable,
                    existingCacheBytes: totalCachedBytes,
                    limit: limit
                )
            }
        }

        var filesToRemove = collectEvictionTargetsLocked()
        if let supersededURL { filesToRemove.append(supersededURL) }
        if !filesToRemove.isEmpty {
            await Self.removeFilesOffActor(filesToRemove)
        }
    }

    public func totalSizeBytes() -> Int64 {
        warmUp()
        return totalCachedBytes
    }

    public func clearAll() async {
        warmUp()
        clearGeneration &+= 1
        var urlsToRemove = chunkFiles.values.map(\.url)
        urlsToRemove.append(rootDirectory.appendingPathComponent(Self.lengthsFilename))
        chunkFiles.removeAll()
        chunkIdsByKeyHash.removeAll()
        protectedChunkIds.removeAll()
        protectedChunkIdsByKeyHash.removeAll()
        episodeLengths.removeAll()
        totalCachedBytes = 0
        protectedBytes = 0
        bytesWrittenSinceHeadroomCheck = 0
        await Self.removeFilesOffActor(urlsToRemove)
    }

    private func removeSavedEntryLocked(id: String, entry: ChunkEntry) {
        savedChunkFiles.removeValue(forKey: id)
        if var set = savedChunkIdsByKeyHash[entry.cacheKeyHash] {
            set.remove(id)
            if set.isEmpty {
                savedChunkIdsByKeyHash.removeValue(forKey: entry.cacheKeyHash)
            } else {
                savedChunkIdsByKeyHash[entry.cacheKeyHash] = set
            }
        }
        totalSavedBytes = max(0, totalSavedBytes - entry.size)
    }

    private func removeEntryLocked(id: String, entry: ChunkEntry) {
        chunkFiles.removeValue(forKey: id)
        if var set = chunkIdsByKeyHash[entry.cacheKeyHash] {
            set.remove(id)
            if set.isEmpty {
                chunkIdsByKeyHash.removeValue(forKey: entry.cacheKeyHash)
            } else {
                chunkIdsByKeyHash[entry.cacheKeyHash] = set
            }
        }
        totalCachedBytes = max(0, totalCachedBytes - entry.size)
        if protectedChunkIds.remove(id) != nil {
            protectedBytes = max(0, protectedBytes - entry.size)
            if var pSet = protectedChunkIdsByKeyHash[entry.cacheKeyHash] {
                pSet.remove(id)
                if pSet.isEmpty {
                    protectedChunkIdsByKeyHash.removeValue(forKey: entry.cacheKeyHash)
                } else {
                    protectedChunkIdsByKeyHash[entry.cacheKeyHash] = pSet
                }
            }
        }
    }

    private func collectEvictionTargetsLocked() -> [URL] {
        guard totalCachedBytes > maxCacheBytes else { return [] }
        let target = Int64(Double(maxCacheBytes) * 0.85)
        let protectedCap = Int64(Double(maxCacheBytes) * Self.protectedBudgetRatio)
        var evictedURLs: [URL] = []

        // Phase 1: Evict oldest Tier B (unpinned watched chunks) first!
        let unpinned = chunkFiles
            .filter { !protectedChunkIds.contains($0.key) }
            .sorted { $0.value.touchedAt < $1.value.touchedAt }
        for (id, entry) in unpinned {
            guard totalCachedBytes > target else { break }
            removeEntryLocked(id: id, entry: entry)
            evictedURLs.append(entry.url)
        }

        // Phase 2: Only evict oldest Tier A pinned chunks if over total target or protected cap
        if totalCachedBytes > target || protectedBytes > protectedCap {
            let pinned = chunkFiles
                .filter { protectedChunkIds.contains($0.key) }
                .sorted { $0.value.touchedAt < $1.value.touchedAt }
            for (id, entry) in pinned {
                guard totalCachedBytes > target || protectedBytes > protectedCap else { break }
                removeEntryLocked(id: id, entry: entry)
                evictedURLs.append(entry.url)
            }
        }
        return evictedURLs
    }

    private func chunkId(cacheKey: String, chunkOffset: Int64) -> String {
        "\(Self.fnv1a64Hex(cacheKey))_\(chunkOffset)"
    }

    private static func fnv1a64Hex(_ input: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for b in input.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    private nonisolated static func runDiskIO<T: Sendable>(
        priority: TaskPriority,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await Task.detached(priority: priority, operation: work).value
    }

    private nonisolated static func removeFilesOffActor(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        await runDiskIO(priority: .background) {
            Self.removeFilesSync(urls)
        }
    }

    private nonisolated static func removeFilesSync(_ urls: [URL]) {
        let fm = FileManager.default
        for url in urls {
            try? fm.removeItem(at: url)
        }
    }

    private nonisolated static func migrateV1IfNeeded(in dir: URL) {
        let fm = FileManager.default
        let marker = dir.appendingPathComponent(v2MarkerFilename)
        guard !fm.fileExists(atPath: marker.path) else { return }
        if let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: []) {
            for url in urls where url.pathExtension == "chk" {
                try? fm.removeItem(at: url)
            }
        }
        try? Data("v2".utf8).write(to: marker, options: .atomic)
    }

    private nonisolated static func availableDiskBytes(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let cap = values?.volumeAvailableCapacity, cap > 0 {
            return Int64(cap)
        }
        return 4 * 1024 * 1024 * 1024
    }

    private nonisolated static func loadEpisodeLengths(in dir: URL) -> [String: Int64] {
        let file = dir.appendingPathComponent(lengthsFilename)
        guard let data = try? Data(contentsOf: file),
              let map = try? JSONDecoder().decode([String: Int64].self, from: data) else {
            return [:]
        }
        return map
    }

    private nonisolated static func saveEpisodeLengths(_ map: [String: Int64], in dir: URL) {
        let file = dir.appendingPathComponent(lengthsFilename)
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private nonisolated static func loadSavedKeys(in dir: URL) -> Set<String> {
        let file = dir.appendingPathComponent(savedKeysFilename)
        guard let data = try? Data(contentsOf: file),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(arr)
    }

    private nonisolated static func saveSavedKeys(_ keys: Set<String>, in dir: URL) {
        let file = dir.appendingPathComponent(savedKeysFilename)
        if let data = try? JSONEncoder().encode(Array(keys)) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private nonisolated static func scanExistingChunks(
        in dir: URL
    ) -> (entries: [String: ChunkEntry], idsByHash: [String: Set<String>], totalBytes: Int64) {
        var entries: [String: ChunkEntry] = [:]
        var idsByHash: [String: Set<String>] = [:]
        var total: Int64 = 0
        var supersededURLs: [URL] = []
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (entries, idsByHash, 0)
        }
        for url in urls where url.pathExtension == "chk" {
            let filename = url.deletingPathExtension().lastPathComponent
            // Accept existing v2 <hash>_<offset>.chk files as well as uniquely named writes.
            let parts = filename.split(separator: "_", maxSplits: 2)
            guard parts.count >= 2, let offset = Int64(parts[1]), offset >= 0 else { continue }
            let hash = String(parts[0])
            let id = "\(hash)_\(offset)"
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let touched = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let existing = entries[id] {
                if existing.touchedAt > touched ||
                    (existing.touchedAt == touched && existing.url.lastPathComponent > url.lastPathComponent) {
                    supersededURLs.append(url)
                    continue
                }
                total -= existing.size
                supersededURLs.append(existing.url)
            }
            entries[id] = ChunkEntry(url: url, size: size, touchedAt: touched, cacheKeyHash: hash, offset: offset)
            idsByHash[hash, default: []].insert(id)
            total += size
        }
        removeFilesSync(supersededURLs)
        return (entries, idsByHash, total)
    }
}
