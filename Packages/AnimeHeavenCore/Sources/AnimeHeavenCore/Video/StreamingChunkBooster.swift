import Foundation

public struct StreamSessionDescriptor: Sendable {
    public let sessionId: String
    public let cacheKey: String
    public let episodeKey: String?
    public let mirrors: [String]
    public let totalLength: Int64
    public let preferExplicitOrder: Bool

    public init(
        sessionId: String,
        cacheKey: String,
        episodeKey: String?,
        mirrors: [String],
        totalLength: Int64,
        preferExplicitOrder: Bool = false
    ) {
        self.sessionId = sessionId
        self.cacheKey = cacheKey
        self.episodeKey = episodeKey
        self.mirrors = mirrors
        self.totalLength = totalLength
        self.preferExplicitOrder = preferExplicitOrder
    }

    public func replacingMirrors(_ newMirrors: [String]) -> StreamSessionDescriptor {
        StreamSessionDescriptor(
            sessionId: sessionId,
            cacheKey: cacheKey,
            episodeKey: episodeKey,
            mirrors: newMirrors,
            totalLength: totalLength,
            preferExplicitOrder: preferExplicitOrder
        )
    }
}

private enum RangeFetchOutcome: Sendable {
    case success(Data, Int64)
    case authOrExpired(Int)
    case invalidResponse(Int?)
    case networkError
    case cancelled
}

/// Fast buffered HTTP-Range downloader backed by `URLSessionDataDelegate`.
/// Validates HTTP 206 `Content-Range`, `Content-Type`, and `Content-Encoding` immediately
/// in `didReceive response` (cancelling bad responses with 0 wasted bytes) and appends
/// incoming `Data` buffers directly without byte-by-byte async iteration.
private final class RangeChunkFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class ActiveFetch {
        let start: Int64
        let end: Int64
        let expectedTotalLength: Int64
        let expectedBytes: Int
        var validatedTotalLength: Int64 = -1
        var buffer = Data()
        private var continuation: CheckedContinuation<RangeFetchOutcome, Never>?

        init(
            start: Int64,
            end: Int64,
            expectedTotalLength: Int64,
            expectedBytes: Int,
            continuation: CheckedContinuation<RangeFetchOutcome, Never>
        ) {
            self.start = start
            self.end = end
            self.expectedTotalLength = expectedTotalLength
            self.expectedBytes = expectedBytes
            self.continuation = continuation
        }

        func takeContinuation() -> CheckedContinuation<RangeFetchOutcome, Never>? {
            let cont = continuation
            continuation = nil
            return cont
        }
    }

    private let lock = NSLock()
    private var active: [Int: ActiveFetch] = [:]
    private var session: URLSession!

    init(configuration: URLSessionConfiguration) {
        super.init()
        self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func flushConnections() {
        session.flush {}
    }

    func invalidate() {
        lock.lock()
        let pending = Array(active.values)
        active.removeAll()
        lock.unlock()
        for fetch in pending {
            fetch.takeContinuation()?.resume(returning: .cancelled)
        }
        session.invalidateAndCancel()
    }

    func fetch(
        request: URLRequest,
        start: Int64,
        end: Int64,
        expectedTotalLength: Int64
    ) async -> RangeFetchOutcome {
        let expectedBytes = Int(max(0, end - start + 1))
        guard expectedBytes > 0 else { return .invalidResponse(nil) }

        let task = session.dataTask(with: request)
        let taskId = task.taskIdentifier

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<RangeFetchOutcome, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                    return
                }
                let entry = ActiveFetch(
                    start: start,
                    end: end,
                    expectedTotalLength: expectedTotalLength,
                    expectedBytes: expectedBytes,
                    continuation: continuation
                )
                self.lock.lock()
                self.active[taskId] = entry
                self.lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.lock.lock()
            let entry = self.active.removeValue(forKey: taskId)
            self.lock.unlock()
            task.cancel()
            entry?.takeContinuation()?.resume(returning: .cancelled)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let taskId = dataTask.taskIdentifier
        lock.lock()
        guard let entry = active[taskId] else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            active.removeValue(forKey: taskId)
            let cont = entry.takeContinuation()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(returning: .invalidResponse(nil))
            return
        }
        if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 410 {
            active.removeValue(forKey: taskId)
            let cont = entry.takeContinuation()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(returning: .authOrExpired(http.statusCode))
            return
        }
        guard let total = StreamingChunkBooster.validatedRangeLength(http, start: entry.start, end: entry.end),
              entry.expectedTotalLength <= 0 || total == entry.expectedTotalLength else {
            active.removeValue(forKey: taskId)
            let cont = entry.takeContinuation()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(returning: .invalidResponse(http.statusCode))
            return
        }
        entry.validatedTotalLength = total
        entry.buffer.reserveCapacity(entry.expectedBytes)
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let taskId = dataTask.taskIdentifier
        lock.lock()
        guard let entry = active[taskId] else {
            lock.unlock()
            return
        }
        let remaining = entry.expectedBytes - entry.buffer.count
        if remaining > 0 {
            if data.count <= remaining {
                entry.buffer.append(data)
            } else {
                entry.buffer.append(data.prefix(remaining))
            }
        }
        if entry.buffer.count >= entry.expectedBytes {
            active.removeValue(forKey: taskId)
            let resultData = entry.buffer
            let total = entry.validatedTotalLength
            let cont = entry.takeContinuation()
            lock.unlock()
            dataTask.cancel()
            cont?.resume(returning: .success(resultData, total))
            return
        }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskId = task.taskIdentifier
        lock.lock()
        guard let entry = active.removeValue(forKey: taskId) else {
            lock.unlock()
            return
        }
        let data = entry.buffer
        let expected = entry.expectedBytes
        let total = entry.validatedTotalLength
        let cont = entry.takeContinuation()
        lock.unlock()

        guard let cont else { return }
        if error == nil && data.count == expected {
            cont.resume(returning: .success(data, total))
        } else if let urlErr = error as? URLError, urlErr.code == .cancelled {
            cont.resume(returning: .cancelled)
        } else if error != nil {
            cont.resume(returning: .networkError)
        } else {
            cont.resume(returning: .invalidResponse(nil))
        }
    }
}

/// Multi-mirror parallel HTTP-Range chunk booster + MP4 `moov` seek indexer powering
/// `LocalStreamProxyServer`. Uses dynamic network-aware lookahead (up to 512 MB on Wi-Fi/VPN,
/// 64 MB on Cellular), fast buffered `URLSessionDataDelegate` downloads, mutable hot-swappable
/// mirrors on IP/VPN changes, exact MP4 keyframe resume & post-OP targeting, and Tier-A protection.
public actor StreamingChunkBooster {
    public static let defaultPreloadBytes: Int64 = 4 * 1024 * 1024
    public static let minPlayableHotBytes: Int64 = 1536 * 1024
    private static let fallbackTailMoovChunks: Int = 3
    private static let trailingDemoteBackBufferMs: Int64 = 300_000 // 5 min
    private static let trailingDemoteStepBytes: Int64 = 4 * 1024 * 1024
    private static let pinReapplyStepBytes: Int64 = 4 * 1024 * 1024
    private static let mirrorRefreshCooldownMs: Int64 = 8_000

    public let diskCache: DiskChunkCache
    public let mirrorHealthTracker: MirrorHealthTracker
    private let networkPolicy: NetworkPolicy?
    private let rangeFetcher: RangeChunkFetcher
    private let probeSession: URLSession
    private let probeMetaByUrl = LruCache<String, VideoProbeMeta>(maxEntries: 128)
    private let videoIndexByEpisode = LruCache<String, EpisodeVideoIndex>(maxEntries: 160)
    private var onVideoIndexReady: (@Sendable (EpisodeVideoIndex) async -> Void)?
    private var onMirrorsNeedRefresh: (@Sendable (String) async -> [String]?)?

    private var activeSession: StreamSessionDescriptor?
    private var mirrorsBySessionId: [String: [String]] = [:]
    private var boosterTask: Task<Void, Never>?
    private var isPausedForBackground: Bool = false
    private var inFlightChunks: [String: Task<Data?, Never>] = [:]
    private var preloadTasks: [String: Task<Void, Never>] = [:]
    private var inFlightMirrorRefreshes: [String: Task<[String]?, Never>] = [:]
    private var lastMirrorRefreshAtMs: [String: Int64] = [:]

    private var currentPlayheadMs: Int64 = 0
    private var currentDurationMs: Int64 = 0
    private var currentOpEndMs: Int64 = 0
    private var lastDemotedTrailingByte: Int64 = 0
    private var lastPinnedAnchorOffset: Int64 = -1
    private var seekRevision: UInt64 = 0
    private var routeChangeEpoch: UInt64 = 0
    private var retrySleep: Task<Void, Never>?

    public init(
        diskCache: DiskChunkCache,
        mirrorHealthTracker: MirrorHealthTracker = MirrorHealthTracker(),
        networkPolicy: NetworkPolicy? = nil,
        videoSessionConfiguration: URLSessionConfiguration? = nil,
        probeSessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.diskCache = diskCache
        self.mirrorHealthTracker = mirrorHealthTracker
        self.networkPolicy = networkPolicy

        let videoConfig: URLSessionConfiguration
        if let custom = videoSessionConfiguration {
            videoConfig = custom
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 12
            cfg.timeoutIntervalForResource = 45
            cfg.httpMaximumConnectionsPerHost = 12
            cfg.waitsForConnectivity = true
            cfg.allowsExpensiveNetworkAccess = true
            cfg.allowsConstrainedNetworkAccess = true
            cfg.httpShouldSetCookies = false
            cfg.urlCache = nil
            videoConfig = cfg
        }
        self.rangeFetcher = RangeChunkFetcher(configuration: videoConfig)

        let probeConfig: URLSessionConfiguration
        if let custom = probeSessionConfiguration {
            probeConfig = custom
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 3.5
            cfg.timeoutIntervalForResource = 4.5
            cfg.httpMaximumConnectionsPerHost = 12
            cfg.allowsExpensiveNetworkAccess = true
            cfg.allowsConstrainedNetworkAccess = true
            cfg.httpShouldSetCookies = false
            cfg.urlCache = nil
            probeConfig = cfg
        }
        self.probeSession = URLSession(configuration: probeConfig)
    }

    deinit {
        boosterTask?.cancel()
        retrySleep?.cancel()
        rangeFetcher.invalidate()
        probeSession.invalidateAndCancel()
    }

    public func setVideoIndexPersistence(_ handler: @escaping @Sendable (EpisodeVideoIndex) async -> Void) {
        onVideoIndexReady = handler
    }

    public func setMirrorsRefreshHandler(_ handler: @escaping @Sendable (String) async -> [String]?) {
        onMirrorsNeedRefresh = handler
    }

    public func updateSessionMirrors(sessionId: String, mirrors: [String]) {
        guard !mirrors.isEmpty else { return }
        mirrorsBySessionId[sessionId] = mirrors
        if let active = activeSession, active.sessionId == sessionId {
            activeSession = active.replacingMirrors(mirrors)
            retrySleep?.cancel()
        }
    }

    public func updateActiveMirrors(episodeKey: String, mirrors: [String]) {
        guard !mirrors.isEmpty, let active = activeSession, active.episodeKey == episodeKey else { return }
        updateSessionMirrors(sessionId: active.sessionId, mirrors: mirrors)
    }

    public func onNetworkRouteChanged() {
        mirrorHealthTracker.clearTransientCooldowns()
        probeMetaByUrl.clear()
        rangeFetcher.flushConnections()
        probeSession.flush {}
        routeChangeEpoch &+= 1
        retrySleep?.cancel()
    }

    public func pauseBoostingForBackground() {
        isPausedForBackground = true
        boosterTask?.cancel()
        boosterTask = nil
        retrySleep?.cancel()
        retrySleep = nil
    }

    public func resumeBoostingAfterBackground() {
        isPausedForBackground = false
        guard let session = activeSession, boosterTask == nil else { return }
        let sid = session.sessionId
        boosterTask = Task.detached(priority: .utility) { [weak self] in
            await self?.runBoosterLoop(sessionId: sid)
        }
    }

    public func trimMemory() {
        probeMetaByUrl.clear()
        let activeEpKey = activeSession?.episodeKey
        let activeIdx = activeEpKey.flatMap { videoIndexByEpisode.get($0) }
        videoIndexByEpisode.clear()
        if let activeEpKey, let activeIdx {
            videoIndexByEpisode.set(activeEpKey, value: activeIdx)
        }
    }

    public func hydrateVideoIndices(_ indices: [EpisodeVideoIndex]) async {
        for idx in indices where !idx.episodeKey.isEmpty && idx.contentLength >= MirrorHealthTracker.minValidVideoBytes {
            videoIndexByEpisode.set(idx.episodeKey, value: idx)
            await diskCache.recordEpisodeLength(episodeKey: idx.episodeKey, contentLength: idx.contentLength)
            let key = DiskChunkCache.buildEpisodeCacheKey(episodeKey: idx.episodeKey, contentLength: idx.contentLength, fallbackUrl: "")
            var pinOffsets: [Int64] = [0]
            if idx.moovOffset >= 0 && idx.moovSize > 0 {
                var c = DiskChunkCache.alignChunkStart(idx.moovOffset)
                let end = min(idx.contentLength, idx.moovOffset + idx.moovSize)
                while c < end {
                    pinOffsets.append(c)
                    c += DiskChunkCache.chunkSizeBytes
                }
            }
            await diskCache.markHotWindow(cacheKey: key, offsets: pinOffsets)
        }
    }

    public func videoIndex(for episodeKey: String?) -> EpisodeVideoIndex? {
        guard let episodeKey, !episodeKey.isEmpty else { return nil }
        return videoIndexByEpisode.get(episodeKey)
    }

    public func cachedProbeMeta(for url: String) -> VideoProbeMeta? {
        probeMetaByUrl.get(url)
    }

    public func resolveKnownContentLength(episodeKey: String?, url: String? = nil) async -> Int64 {
        if let url, let meta = probeMetaByUrl.get(url), meta.contentLength >= MirrorHealthTracker.minValidVideoBytes {
            return meta.contentLength
        }
        if let episodeKey, !episodeKey.isEmpty {
            if let idx = videoIndexByEpisode.get(episodeKey), idx.contentLength >= MirrorHealthTracker.minValidVideoBytes {
                return idx.contentLength
            }
            let diskLen = await diskCache.knownContentLength(episodeKey: episodeKey)
            if diskLen >= MirrorHealthTracker.minValidVideoBytes {
                return diskLen
            }
        }
        return -1
    }

    public func resolveCacheKey(episodeKey: String?, url: String) async -> String {
        let len = await resolveKnownContentLength(episodeKey: episodeKey, url: url)
        return DiskChunkCache.buildEpisodeCacheKey(episodeKey: episodeKey, contentLength: len, fallbackUrl: url)
    }

    public func resolveTotalLength(urls: [String], episodeKey: String? = nil) async -> Int64 {
        for url in urls {
            if let meta = probeMetaByUrl.get(url), meta.contentLength >= MirrorHealthTracker.minValidVideoBytes {
                return meta.contentLength
            }
        }
        return await resolveKnownContentLength(episodeKey: episodeKey)
    }

    public func hasPlayableHotWindow(
        episodeKey: String?,
        cacheKey: String,
        resumePositionMs: Int64,
        estimatedDurationMs: Int64 = 0,
        minBytes: Int64 = minPlayableHotBytes
    ) async -> Bool {
        let totalLen = await resolveKnownContentLength(episodeKey: episodeKey)
        guard totalLen >= MirrorHealthTracker.minValidVideoBytes else { return false }
        guard await diskCache.hasChunk(cacheKey: cacheKey, chunkOffset: 0) else { return false }

        let idx = videoIndex(for: episodeKey)
        if let idx, idx.isMoovAtTail, idx.moovSize > 0 {
            let moovLen = min(idx.moovSize, totalLen - idx.moovOffset)
            let cachedMoov = await diskCache.cachedBytesInWindow(
                cacheKey: cacheKey,
                startOffset: idx.moovOffset,
                windowBytes: moovLen,
                totalLength: totalLen
            )
            if cachedMoov < moovLen { return false }
        }

        let effectiveDur = (idx?.durationMs ?? 0) > 0 ? (idx?.durationMs ?? 0) : estimatedDurationMs
        let targetStart: Int64
        if resumePositionMs > 10_000 && effectiveDur > 0 {
            targetStart = DiskChunkCache.alignChunkStart(
                DiskChunkCache.resolveByteOffset(
                    videoIndex: idx,
                    positionMs: resumePositionMs,
                    durationMs: effectiveDur,
                    totalLength: totalLen
                )
            )
        } else {
            targetStart = 0
        }

        let windowLen = min(minBytes, max(0, totalLen - targetStart))
        guard windowLen > 0 else { return false }
        let cached = await diskCache.cachedBytesInWindow(
            cacheKey: cacheKey,
            startOffset: targetStart,
            windowBytes: windowLen,
            totalLength: totalLen
        )
        return cached >= (windowLen * 3) / 4
    }

    public func probeMirrorsInBackground(urls: [String]) {
        let distinct = Array(NSOrderedSet(array: urls).compactMap { $0 as? String })
        let needsProbe = distinct.filter {
            probeMetaByUrl.get($0) == nil || !mirrorHealthTracker.hasFreshStats(url: $0)
        }
        guard !needsProbe.isEmpty else { return }
        for url in needsProbe {
            Task.detached(priority: .utility) { [weak self] in
                _ = await self?.probeSingleMirror(url)
            }
        }
    }

    public func probeMirrorsForPlayback(urls: [String], maxWaitMs: Int64 = 900) async {
        let distinct = Array(NSOrderedSet(array: urls).compactMap { $0 as? String })
        guard !distinct.isEmpty else { return }

        let alreadyHaveValid = distinct.contains { url in
            guard let meta = probeMetaByUrl.get(url) else { return false }
            return meta.contentLength >= MirrorHealthTracker.minValidVideoBytes
        }

        let needsProbe = distinct.filter { url in
            probeMetaByUrl.get(url) == nil || !mirrorHealthTracker.hasFreshStats(url: url)
        }
        guard !needsProbe.isEmpty else { return }

        if alreadyHaveValid {
            probeMirrorsInBackground(urls: needsProbe)
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let state = ProbeRaceState(remaining: needsProbe.count, continuation: continuation)

            for url in needsProbe {
                Task.detached(priority: .userInitiated) { [weak self] in
                    let meta = await self?.probeSingleMirror(url)
                    if let meta, meta.contentLength >= MirrorHealthTracker.minValidVideoBytes {
                        state.finishNow()
                    } else {
                        state.decrementAndFinishIfZero()
                    }
                }
            }

            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .milliseconds(maxWaitMs))
                state.finishNow()
            }
        }
    }

    public func probeMirrorsSpeed(urls: [String]) async {
        let distinct = Array(NSOrderedSet(array: urls).compactMap { $0 as? String })
        let needsProbe = distinct.filter {
            probeMetaByUrl.get($0) == nil || !mirrorHealthTracker.hasFreshStats(url: $0)
        }
        guard !needsProbe.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for url in needsProbe {
                group.addTask {
                    _ = await self.probeSingleMirror(url)
                }
            }
        }
    }

    @discardableResult
    public func probeSingleMirror(_ urlString: String) async -> VideoProbeMeta? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(AnimeHeavenClient.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("\(AnimeHeavenClient.baseURL)/", forHTTPHeaderField: "Referer")
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let start = Date()
        do {
            let (bytes, response) = try await probeSession.bytes(for: request)
            defer { bytes.task.cancel() }
            let latencyMs = max(1, Int64(Date().timeIntervalSince(start) * 1000))
            guard let http = response as? HTTPURLResponse,
                  let totalLength = Self.validatedRangeLength(http, start: 0, end: 0) else {
                if networkPolicy?.isInHandoffOrOffline != true {
                    mirrorHealthTracker.recordFailure(url: urlString)
                }
                return nil
            }
            let supportsRanges = http.statusCode == 206

            if totalLength > 0 && totalLength < MirrorHealthTracker.minValidVideoBytes {
                mirrorHealthTracker.recordStubVideo(url: urlString)
            } else {
                mirrorHealthTracker.recordSuccess(url: urlString, latencyMs: latencyMs)
            }

            let meta = VideoProbeMeta(
                url: urlString,
                contentLength: totalLength,
                supportsRanges: supportsRanges,
                latencyMs: latencyMs
            )
            probeMetaByUrl.set(urlString, value: meta)
            return meta
        } catch {
            if !Task.isCancelled && networkPolicy?.isInHandoffOrOffline != true {
                mirrorHealthTracker.recordFailure(url: urlString)
            }
            return nil
        }
    }

    // MARK: - Background Playback Booster

    public func startBoosting(
        session: StreamSessionDescriptor,
        resumePositionMs: Int64 = 0,
        estimatedDurationMs: Int64 = 0,
        opEndMs: Int64 = 0
    ) {
        stopBoosting()
        isPausedForBackground = false
        activeSession = session
        mirrorsBySessionId[session.sessionId] = session.mirrors
        currentPlayheadMs = max(0, resumePositionMs)
        let idxDur = videoIndex(for: session.episodeKey)?.durationMs ?? 0
        currentDurationMs = estimatedDurationMs > 0 ? estimatedDurationMs : idxDur
        currentOpEndMs = max(0, opEndMs)
        lastDemotedTrailingByte = 0
        lastPinnedAnchorOffset = -1

        let sid = session.sessionId
        boosterTask = Task.detached(priority: .utility) { [weak self] in
            await self?.runBoosterLoop(sessionId: sid)
        }
    }

    public func updatePlayhead(positionMs: Int64, durationMs: Int64, opEndMs: Int64) {
        let clamped = max(0, positionMs)
        let delta = abs(clamped - currentPlayheadMs)
        currentPlayheadMs = clamped
        if durationMs > 0 { currentDurationMs = durationMs }
        if opEndMs > 0 { currentOpEndMs = opEndMs }
        if delta > 4_000 {
            seekRevision &+= 1
            lastPinnedAnchorOffset = -1
            retrySleep?.cancel()
        }

        if let session = activeSession, clamped > Self.trailingDemoteBackBufferMs, currentDurationMs > 0 {
            let behindMs = clamped - Self.trailingDemoteBackBufferMs
            let idx = videoIndex(for: session.episodeKey)
            let behindByte = DiskChunkCache.resolveByteOffset(
                videoIndex: idx,
                positionMs: behindMs,
                durationMs: currentDurationMs,
                totalLength: session.totalLength
            )
            if behindByte > DiskChunkCache.chunkSizeBytes * 2,
               behindByte - lastDemotedTrailingByte >= Self.trailingDemoteStepBytes {
                lastDemotedTrailingByte = behindByte
                let aligned = DiskChunkCache.alignChunkStart(behindByte)
                let cacheKey = session.cacheKey
                Task.detached(priority: .background) { [diskCache] in
                    await diskCache.demoteTrailingChunks(cacheKey: cacheKey, behindOffset: aligned)
                }
            }
        }
    }

    public func stopBoosting() {
        boosterTask?.cancel()
        boosterTask = nil
        retrySleep?.cancel()
        retrySleep = nil
        isPausedForBackground = false
        if let sid = activeSession?.sessionId {
            mirrorsBySessionId.removeValue(forKey: sid)
        }
        activeSession = nil
        lastPinnedAnchorOffset = -1
    }

    public func stopBoosting(sessionId: String) {
        mirrorsBySessionId.removeValue(forKey: sessionId)
        if activeSession?.sessionId == sessionId { stopBoosting() }
    }

    public func markEpisodeCompleted(episodeKey: String?, cacheKey: String?) async {
        if let cacheKey, !cacheKey.isEmpty {
            await diskCache.unpinKey(cacheKey: cacheKey)
        }
    }

    public func preloadVideoHead(
        episodeKey: String,
        allSources: [String],
        bytesToCache: Int64 = defaultPreloadBytes,
        resumePositionMs: Int64 = 0,
        estimatedDurationMs: Int64 = 24 * 60_000,
        opEndMs: Int64 = 85_000,
        pinTierA: Bool = true
    ) {
        guard !episodeKey.isEmpty, !allSources.isEmpty, bytesToCache > 0 else { return }
        if preloadTasks[episodeKey] != nil { return }

        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = await self.runPreloadVideoHead(
                episodeKey: episodeKey,
                allSources: allSources,
                bytesToCache: bytesToCache,
                resumePositionMs: resumePositionMs,
                estimatedDurationMs: estimatedDurationMs,
                opEndMs: opEndMs,
                pinTierA: pinTierA
            )
            await self.clearPreloadHandle(episodeKey)
        }
        preloadTasks[episodeKey] = task
    }

    /// Runs parallel multi-mirror head + `moov` + resume/OP warming and returns the resolved
    /// `cacheKey` if playable bytes are now committed to `DiskChunkCache`.
    public func preloadVideoHeadAndAwait(
        episodeKey: String,
        allSources: [String],
        bytesToCache: Int64 = defaultPreloadBytes,
        resumePositionMs: Int64 = 0,
        estimatedDurationMs: Int64 = 24 * 60_000,
        opEndMs: Int64 = 85_000,
        pinTierA: Bool = true
    ) async -> String? {
        guard !episodeKey.isEmpty, !allSources.isEmpty, bytesToCache > 0 else { return nil }
        if let existing = preloadTasks[episodeKey] {
            await existing.value
        }
        let task = Task.detached(priority: .utility) { [weak self] () -> String? in
            guard let self else { return nil }
            let key = await self.runPreloadVideoHead(
                episodeKey: episodeKey,
                allSources: allSources,
                bytesToCache: bytesToCache,
                resumePositionMs: resumePositionMs,
                estimatedDurationMs: estimatedDurationMs,
                opEndMs: opEndMs,
                pinTierA: pinTierA
            )
            await self.clearPreloadHandle(episodeKey)
            return key
        }
        preloadTasks[episodeKey] = Task { _ = await task.value }
        return await task.value
    }

    /// Checks on-disk cached bytes in the target resume/head window without performing network I/O.
    public func cachedBytesInTargetWindow(
        episodeKey: String,
        fallbackUrl: String,
        targetBytes: Int64,
        resumePositionMs: Int64 = 0,
        estimatedDurationMs: Int64 = 24 * 60_000
    ) async -> (cacheKey: String, cachedBytes: Int64, windowBytes: Int64, hasPlayableHead: Bool)? {
        let totalLength = await resolveKnownContentLength(episodeKey: episodeKey, url: fallbackUrl)
        guard totalLength >= MirrorHealthTracker.minValidVideoBytes, targetBytes > 0 else { return nil }
        let cacheKey = DiskChunkCache.buildEpisodeCacheKey(
            episodeKey: episodeKey,
            contentLength: totalLength,
            fallbackUrl: fallbackUrl
        )
        let idx = videoIndexByEpisode.get(episodeKey)
        let effectiveDur = (idx?.durationMs ?? 0) > 0 ? (idx?.durationMs ?? 0) : estimatedDurationMs
        let targetStart: Int64
        if resumePositionMs > 10_000 && effectiveDur > 0 {
            targetStart = DiskChunkCache.alignChunkStart(
                DiskChunkCache.resolveByteOffset(
                    videoIndex: idx,
                    positionMs: resumePositionMs,
                    durationMs: effectiveDur,
                    totalLength: totalLength
                )
            )
        } else {
            targetStart = 0
        }
        let windowLen = min(targetBytes, max(0, totalLength - targetStart))
        guard windowLen > 0 else { return nil }
        let cached = await diskCache.cachedBytesInWindow(
            cacheKey: cacheKey,
            startOffset: targetStart,
            windowBytes: windowLen,
            totalLength: totalLength
        )
        let playable = await hasPlayableHotWindow(
            episodeKey: episodeKey,
            cacheKey: cacheKey,
            resumePositionMs: resumePositionMs,
            estimatedDurationMs: effectiveDur
        )
        return (cacheKey: cacheKey, cachedBytes: cached, windowBytes: windowLen, hasPlayableHead: playable)
    }

    /// Ensures chunk 0, `moov` atom chunks, and the active resume window are marked Tier A.
    public func ensureHotWindowPinned(
        episodeKey: String,
        cacheKey: String,
        resumePositionMs: Int64 = 0,
        estimatedDurationMs: Int64 = 24 * 60_000,
        targetBytes: Int64 = defaultPreloadBytes
    ) async {
        let totalLength = await resolveKnownContentLength(episodeKey: episodeKey)
        guard totalLength >= MirrorHealthTracker.minValidVideoBytes else { return }
        let idx = videoIndexByEpisode.get(episodeKey)
        let effectiveDur = (idx?.durationMs ?? 0) > 0 ? (idx?.durationMs ?? 0) : estimatedDurationMs
        var offsets = DiskChunkCache.buildInitialWindowChunks(
            totalLength: totalLength,
            targetBytes: targetBytes,
            resumePositionMs: resumePositionMs,
            estimatedDurationMs: effectiveDur,
            opEndMs: 85_000,
            videoIndex: idx
        )
        if let idx, idx.moovOffset >= 0, idx.moovSize > 0 {
            var c = DiskChunkCache.alignChunkStart(idx.moovOffset)
            let end = min(totalLength, idx.moovOffset + idx.moovSize)
            while c < end {
                offsets.append(c)
                c += DiskChunkCache.chunkSizeBytes
            }
        }
        if !offsets.isEmpty {
            await diskCache.markHotWindow(cacheKey: cacheKey, offsets: offsets)
        }
    }

    /// Low-priority sequential rolling buffer from the resume frontier up to `maxBytes`.
    /// Yields to user work via `shouldYield` and stops if an active playback session starts.
    @discardableResult
    public func boostSequentialWindow(
        episodeKey: String,
        allSources: [String],
        maxBytes: Int64,
        resumePositionMs: Int64 = 0,
        estimatedDurationMs: Int64 = 24 * 60_000,
        pinTierA: Bool = true,
        shouldYield: @Sendable () async -> Bool = { false }
    ) async -> Int64 {
        guard !episodeKey.isEmpty, !allSources.isEmpty, maxBytes > 0 else { return 0 }
        guard activeSession == nil, !isPausedForBackground else { return 0 }

        var totalLength = await resolveTotalLength(urls: allSources, episodeKey: episodeKey)
        if totalLength < MirrorHealthTracker.minValidVideoBytes {
            await probeMirrorsForPlayback(urls: allSources, maxWaitMs: 900)
            totalLength = await resolveTotalLength(urls: allSources, episodeKey: episodeKey)
        }
        guard totalLength >= MirrorHealthTracker.minValidVideoBytes else { return 0 }
        let ranked = mirrorHealthTracker.rankMirrors(allSources)
        guard let primaryUrl = ranked.first else { return 0 }

        await diskCache.recordEpisodeLength(episodeKey: episodeKey, contentLength: totalLength)
        let cacheKey = DiskChunkCache.buildEpisodeCacheKey(
            episodeKey: episodeKey,
            contentLength: totalLength,
            fallbackUrl: primaryUrl
        )
        let session = StreamSessionDescriptor(
            sessionId: "roll-\(episodeKey)",
            cacheKey: cacheKey,
            episodeKey: episodeKey,
            mirrors: ranked,
            totalLength: totalLength
        )

        let idx = videoIndexByEpisode.get(episodeKey)
        let effectiveDur = (idx?.durationMs ?? 0) > 0 ? (idx?.durationMs ?? 0) : estimatedDurationMs
        let startOffset: Int64
        if resumePositionMs > 10_000 && effectiveDur > 0 {
            startOffset = DiskChunkCache.alignChunkStart(
                DiskChunkCache.resolveByteOffset(
                    videoIndex: idx,
                    positionMs: resumePositionMs,
                    durationMs: effectiveDur,
                    totalLength: totalLength
                )
            )
        } else {
            startOffset = 0
        }

        let windowEnd = min(totalLength, startOffset + maxBytes)
        var allOffsets: [Int64] = []
        var cursor = startOffset
        while cursor < windowEnd {
            allOffsets.append(cursor)
            cursor += DiskChunkCache.chunkSizeBytes
        }
        guard !allOffsets.isEmpty else { return 0 }

        if pinTierA {
            let pinCap = networkPolicy?.activeStreamingPinAheadBytes ?? (128 * 1024 * 1024)
            let pinCount = max(1, Int((pinCap + DiskChunkCache.chunkSizeBytes - 1) / DiskChunkCache.chunkSizeBytes))
            await diskCache.markHotWindow(cacheKey: cacheKey, offsets: [0] + Array(allOffsets.prefix(pinCount)))
        }

        let missing = await diskCache.missingChunkOffsets(cacheKey: cacheKey, offsets: allOffsets)
        var idxCursor = 0
        let batchSize = 2
        while idxCursor < missing.count {
            if Task.isCancelled || isPausedForBackground || activeSession != nil { break }
            if let policy = networkPolicy, policy.isInHandoffOrOffline {
                let connected = await policy.awaitConnected(timeoutSeconds: 10.0)
                if !connected || Task.isCancelled { break }
            }
            if await shouldYield() { break }

            let endIdx = min(missing.count, idxCursor + batchSize)
            let batch = Array(missing[idxCursor..<endIdx])
            idxCursor = endIdx

            let anySuccess = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
                for offset in batch {
                    group.addTask {
                        await self.getOrFetchChunk(session: session, chunkOffset: offset) != nil
                    }
                }
                var ok = false
                for await res in group { ok = ok || res }
                return ok
            }
            if !anySuccess { break }
        }

        return await diskCache.cachedBytesInWindow(
            cacheKey: cacheKey,
            startOffset: startOffset,
            windowBytes: windowEnd - startOffset,
            totalLength: totalLength
        )
    }

    private func runPreloadVideoHead(
        episodeKey: String,
        allSources: [String],
        bytesToCache: Int64,
        resumePositionMs: Int64,
        estimatedDurationMs: Int64,
        opEndMs: Int64,
        pinTierA: Bool = true
    ) async -> String? {
        var totalLength = await resolveTotalLength(urls: allSources, episodeKey: episodeKey)
        if totalLength < MirrorHealthTracker.minValidVideoBytes {
            await probeMirrorsForPlayback(urls: allSources, maxWaitMs: 900)
            totalLength = await resolveTotalLength(urls: allSources, episodeKey: episodeKey)
        }
        guard totalLength >= MirrorHealthTracker.minValidVideoBytes else { return nil }
        let ranked = mirrorHealthTracker.rankMirrors(allSources)
        guard let primaryUrl = ranked.first else { return nil }

        await diskCache.recordEpisodeLength(episodeKey: episodeKey, contentLength: totalLength)
        let cacheKey = DiskChunkCache.buildEpisodeCacheKey(
            episodeKey: episodeKey,
            contentLength: totalLength,
            fallbackUrl: primaryUrl
        )
        let session = StreamSessionDescriptor(
            sessionId: "preload-\(episodeKey)",
            cacheKey: cacheKey,
            episodeKey: episodeKey,
            mirrors: ranked,
            totalLength: totalLength
        )

        // Step 1: Fetch chunk 0 & locate MP4 moov atom (head or multi-chunk tail)
        let chunk0 = await getOrFetchChunk(session: session, chunkOffset: 0)
        if pinTierA {
            await diskCache.markHotWindow(cacheKey: cacheKey, offsets: [0])
        }
        if Task.isCancelled { return nil }

        var resolvedIndex = videoIndexByEpisode.get(episodeKey)
        let moovLoc = chunk0.flatMap { Mp4MoovSeekParser.inspectTopLevelBoxes(headData: $0, totalLength: totalLength) }

        var moovOffsets: [Int64] = []
        if let moovLoc, moovLoc.size >= 16 && moovLoc.size <= Mp4MoovSeekParser.maxMoovParseBytes {
            var c = DiskChunkCache.alignChunkStart(moovLoc.offset)
            let end = min(totalLength, moovLoc.offset + moovLoc.size)
            while c < end {
                moovOffsets.append(c)
                c += DiskChunkCache.chunkSizeBytes
            }
        } else if let chunk0, !DiskChunkCache.containsMoovBox(chunk0) {
            let tailStart = DiskChunkCache.alignChunkStart(max(0, totalLength - 1))
            for step in 0..<Self.fallbackTailMoovChunks {
                let c = tailStart - Int64(step) * DiskChunkCache.chunkSizeBytes
                if c > 0 { moovOffsets.append(c) }
            }
        }

        if !moovOffsets.isEmpty {
            if pinTierA {
                await diskCache.markHotWindow(cacheKey: cacheKey, offsets: moovOffsets)
            }
            await fetchOffsetsParallel(session: session, offsets: moovOffsets, maxConcurrency: 3)
        }

        if resolvedIndex == nil || resolvedIndex?.seekPoints.isEmpty == true {
            if let moovLoc, moovLoc.size >= 16 && moovLoc.size <= Mp4MoovSeekParser.maxMoovParseBytes,
               let moovData = await diskCache.readRange(cacheKey: cacheKey, startOffset: moovLoc.offset, length: Int(moovLoc.size)),
               let parsed = Mp4MoovSeekParser.parseMoovIndex(
                episodeKey: episodeKey,
                contentLength: totalLength,
                moovFileOffset: moovLoc.offset,
                data: moovData,
                dataBaseFileOffset: moovLoc.offset
               ) {
                resolvedIndex = parsed
                videoIndexByEpisode.set(episodeKey, value: parsed)
                if let persist = onVideoIndexReady { await persist(parsed) }
            } else if resolvedIndex == nil {
                let basic = EpisodeVideoIndex(
                    episodeKey: episodeKey,
                    contentLength: totalLength,
                    durationMs: max(0, estimatedDurationMs),
                    updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                )
                resolvedIndex = basic
                videoIndexByEpisode.set(episodeKey, value: basic)
                if let persist = onVideoIndexReady { await persist(basic) }
            }
        }

        let effectiveDur = (resolvedIndex?.durationMs ?? 0) > 0 ? (resolvedIndex?.durationMs ?? 0) : estimatedDurationMs
        let chunks = DiskChunkCache.buildInitialWindowChunks(
            totalLength: totalLength,
            targetBytes: bytesToCache,
            resumePositionMs: resumePositionMs,
            estimatedDurationMs: effectiveDur,
            opEndMs: opEndMs,
            videoIndex: resolvedIndex
        )
        if pinTierA {
            await diskCache.markHotWindow(cacheKey: cacheKey, offsets: chunks)
        }
        await fetchOffsetsParallel(session: session, offsets: chunks, maxConcurrency: 4)

        let ready = await hasPlayableHotWindow(
            episodeKey: episodeKey,
            cacheKey: cacheKey,
            resumePositionMs: resumePositionMs,
            estimatedDurationMs: effectiveDur
        )
        return ready ? cacheKey : nil
    }

    private func fetchOffsetsParallel(session: StreamSessionDescriptor, offsets: [Int64], maxConcurrency: Int) async {
        var uniqueOffsets: [Int64] = []
        var seen = Set<Int64>()
        for offset in offsets where seen.insert(offset).inserted {
            uniqueOffsets.append(offset)
        }
        let missing = await diskCache.missingChunkOffsets(cacheKey: session.cacheKey, offsets: uniqueOffsets)
        guard !missing.isEmpty else { return }

        let workerCap = max(1, min(maxConcurrency, missing.count))
        await withTaskGroup(of: Void.self) { group in
            var idx = 0
            for _ in 0..<workerCap {
                let offset = missing[idx]
                idx += 1
                group.addTask {
                    _ = await self.getOrFetchChunk(session: session, chunkOffset: offset)
                }
            }
            while await group.next() != nil {
                if Task.isCancelled || idx >= missing.count { continue }
                let nextOffset = missing[idx]
                idx += 1
                group.addTask {
                    _ = await self.getOrFetchChunk(session: session, chunkOffset: nextOffset)
                }
            }
        }
    }

    public func cancelPreloadsExcept(_ keepEpisodeKey: String?) {
        let keepSet: Set<String> = keepEpisodeKey.map { [$0] } ?? []
        cancelPreloadsExcept(keepSet)
    }

    public func cancelPreloadsExcept(_ keepKeys: Set<String>) {
        for (key, task) in preloadTasks {
            if !keepKeys.contains(key) {
                task.cancel()
                preloadTasks.removeValue(forKey: key)
            }
        }
    }

    private func clearPreloadHandle(_ key: String) {
        preloadTasks.removeValue(forKey: key)
    }

    private func liveMirrors(for session: StreamSessionDescriptor) -> [String] {
        mirrorsBySessionId[session.sessionId] ?? session.mirrors
    }

    private func requestFreshMirrorsCoalesced(episodeKey: String, sessionId: String) async -> [String]? {
        guard !episodeKey.isEmpty, let handler = onMirrorsNeedRefresh else { return nil }
        if let existing = inFlightMirrorRefreshes[episodeKey] {
            return await existing.value
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if let last = lastMirrorRefreshAtMs[episodeKey], (now - last) < Self.mirrorRefreshCooldownMs {
            return mirrorsBySessionId[sessionId]
        }
        lastMirrorRefreshAtMs[episodeKey] = now

        let task = Task<[String]?, Never> {
            await handler(episodeKey)
        }
        inFlightMirrorRefreshes[episodeKey] = task
        let fresh = await task.value
        inFlightMirrorRefreshes.removeValue(forKey: episodeKey)
        if let fresh, !fresh.isEmpty {
            updateSessionMirrors(sessionId: sessionId, mirrors: fresh)
            return fresh
        }
        return nil
    }

    public func getOrFetchChunk(session: StreamSessionDescriptor, chunkOffset: Int64) async -> Data? {
        guard chunkOffset >= 0 && chunkOffset < session.totalLength else { return nil }
        if let cached = await diskCache.readChunk(cacheKey: session.cacheKey, chunkOffset: chunkOffset) {
            return cached
        }

        let inFlightKey = "\(session.cacheKey)#\(chunkOffset)"
        if let existing = inFlightChunks[inFlightKey] {
            return await existing.value
        }

        let initialMirrors = liveMirrors(for: session)
        let initialRouteEpoch = routeChangeEpoch
        let chunkEnd = min(session.totalLength - 1, chunkOffset + DiskChunkCache.chunkSizeBytes - 1)
        let task = Task.detached(priority: .userInitiated) { [weak self, rangeFetcher, mirrorHealthTracker, diskCache, networkPolicy] () -> Data? in
            var candidateMirrors = initialMirrors
            for pass in 0..<2 {
                if Task.isCancelled { return nil }
                if let policy = networkPolicy, policy.isInHandoffOrOffline {
                    let connected = await policy.awaitConnected(timeoutSeconds: 18.0)
                    guard connected, !Task.isCancelled else { return nil }
                    if let updated = await self?.liveMirrors(for: session), !updated.isEmpty {
                        candidateMirrors = updated
                    }
                }

                let compatible: [String]
                if let self {
                    compatible = await self.filterCompatibleMirrors(candidateMirrors, totalLength: session.totalLength)
                } else {
                    compatible = candidateMirrors
                }
                let rankedMirrors = (session.preferExplicitOrder && pass == 0)
                    ? compatible
                    : mirrorHealthTracker.rankMirrors(compatible)

                var sawAuthOrExpired = false
                var recoveredFromHandoff = false

                for mirrorUrl in rankedMirrors {
                    if Task.isCancelled { return nil }
                    if let policy = networkPolicy, policy.isInHandoffOrOffline {
                        let connected = await policy.awaitConnected(timeoutSeconds: 18.0)
                        guard connected, !Task.isCancelled else { return nil }
                        recoveredFromHandoff = true
                        break
                    }
                    guard let url = URL(string: mirrorUrl) else { continue }
                    var request = URLRequest(url: url)
                    request.setValue(AnimeHeavenClient.userAgent, forHTTPHeaderField: "User-Agent")
                    request.setValue("\(AnimeHeavenClient.baseURL)/", forHTTPHeaderField: "Referer")
                    request.setValue("bytes=\(chunkOffset)-\(chunkEnd)", forHTTPHeaderField: "Range")
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

                    let start = Date()
                    let outcome = await rangeFetcher.fetch(
                        request: request,
                        start: chunkOffset,
                        end: chunkEnd,
                        expectedTotalLength: session.totalLength
                    )

                    switch outcome {
                    case .success(let resultData, _):
                        if Task.isCancelled { return nil }
                        let elapsedMs = max(1, Int64(Date().timeIntervalSince(start) * 1000))
                        mirrorHealthTracker.recordThroughput(
                            url: mirrorUrl,
                            bytesTransferred: Int64(resultData.count),
                            durationMs: elapsedMs
                        )
                        await diskCache.writeChunk(
                            cacheKey: session.cacheKey,
                            chunkOffset: chunkOffset,
                            data: resultData
                        )
                        return resultData

                    case .authOrExpired:
                        sawAuthOrExpired = true
                        break

                    case .invalidResponse:
                        if networkPolicy?.isInHandoffOrOffline != true {
                            mirrorHealthTracker.recordFailure(url: mirrorUrl)
                        }

                    case .networkError:
                        if let policy = networkPolicy, policy.isInHandoffOrOffline {
                            let connected = await policy.awaitConnected(timeoutSeconds: 18.0)
                            guard connected, !Task.isCancelled else { return nil }
                            recoveredFromHandoff = true
                            break
                        } else {
                            mirrorHealthTracker.recordFailure(url: mirrorUrl)
                        }

                    case .cancelled:
                        if Task.isCancelled { return nil }
                    }

                    if sawAuthOrExpired || recoveredFromHandoff {
                        break
                    }
                }

                guard pass == 0, !Task.isCancelled else { break }

                let currentRouteEpoch = await self?.routeChangeEpoch ?? initialRouteEpoch
                let routeChangedDuringAttempt = currentRouteEpoch != initialRouteEpoch
                if sawAuthOrExpired || routeChangedDuringAttempt || recoveredFromHandoff {
                    if let epKey = session.episodeKey,
                       let refreshed = await self?.requestFreshMirrorsCoalesced(episodeKey: epKey, sessionId: session.sessionId),
                       !refreshed.isEmpty {
                        candidateMirrors = refreshed
                        continue
                    }
                    if let latest = await self?.liveMirrors(for: session), !latest.isEmpty {
                        candidateMirrors = latest
                        if recoveredFromHandoff || routeChangedDuringAttempt {
                            continue
                        }
                    }
                }
                break
            }
            return nil
        }

        inFlightChunks[inFlightKey] = task
        let result = await task.value
        inFlightChunks.removeValue(forKey: inFlightKey)
        return result
    }

    private func filterCompatibleMirrors(_ urls: [String], totalLength: Int64) -> [String] {
        urls.filter { url in
            probeMetaByUrl.get(url).map { $0.contentLength == totalLength } ?? true
        }
    }

    public func clearAll() async {
        stopBoosting()
        cancelPreloadsExcept(Set<String>())
        let active = Array(inFlightChunks.values)
        for task in active { task.cancel() }
        for task in active { _ = await task.value }
        probeMetaByUrl.clear()
        videoIndexByEpisode.clear()
        lastMirrorRefreshAtMs.removeAll()
        await diskCache.clearAll()
    }

    static func validatedRangeLength(_ response: HTTPURLResponse, start: Int64, end: Int64) -> Int64? {
        let type = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard !type.hasPrefix("text/"), !type.contains("html"), !type.contains("json"),
              encoding == nil || encoding == "identity" else { return nil }
        let range = response.value(forHTTPHeaderField: "Content-Range")
        if response.statusCode == 200, start == 0, range == nil,
           let rawLength = response.value(forHTTPHeaderField: "Content-Length"),
           let length = Int64(rawLength), length > end { return length }
        guard response.statusCode == 206,
              let range, range.lowercased().hasPrefix("bytes ") else { return nil }
        let fields = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2, let total = Int64(fields[1]), total > end else { return nil }
        let bounds = fields[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, Int64(bounds[0]) == start, Int64(bounds[1]) == end else { return nil }
        return total
    }

    private func runBoosterLoop(sessionId: String) async {
        guard let initialSession = activeSession, initialSession.sessionId == sessionId else { return }

        // Ensure chunk 0 + non-faststart MP4 tail moov are warmed immediately
        if let firstChunk = await getOrFetchChunk(session: initialSession, chunkOffset: 0) {
            if let loc = Mp4MoovSeekParser.inspectTopLevelBoxes(headData: firstChunk, totalLength: initialSession.totalLength),
               loc.size >= 16 && loc.size <= Mp4MoovSeekParser.maxMoovParseBytes {
                var moovOffsets: [Int64] = []
                var c = DiskChunkCache.alignChunkStart(loc.offset)
                let end = min(initialSession.totalLength, loc.offset + loc.size)
                while c < end {
                    moovOffsets.append(c)
                    c += DiskChunkCache.chunkSizeBytes
                }
                await fetchOffsetsParallel(session: initialSession, offsets: moovOffsets, maxConcurrency: 3)
            } else if !DiskChunkCache.containsMoovBox(firstChunk) {
                let tailStart = DiskChunkCache.alignChunkStart(max(0, initialSession.totalLength - 1))
                var tailOffsets: [Int64] = []
                for step in 0..<Self.fallbackTailMoovChunks {
                    let c = tailStart - Int64(step) * DiskChunkCache.chunkSizeBytes
                    if c > 0 { tailOffsets.append(c) }
                }
                await fetchOffsetsParallel(session: initialSession, offsets: tailOffsets, maxConcurrency: 3)
            }
        }

        var backoffMs = 450
        while !Task.isCancelled && !isPausedForBackground,
              let session = activeSession, session.sessionId == sessionId {
            if let policy = networkPolicy, policy.isInHandoffOrOffline {
                _ = await policy.awaitConnected(timeoutSeconds: 18.0)
                continue
            }

            let before = seekRevision
            let idx = videoIndex(for: session.episodeKey)
            let effectiveDur = currentDurationMs > 0 ? currentDurationMs : ((idx?.durationMs ?? 0) > 0 ? (idx?.durationMs ?? 0) : 24 * 60_000)

            // Dynamic network-aware lookahead window: 512 MB unmetered/override, 64 MB metered cellular
            let aheadWindowBytes = networkPolicy?.activeStreamingAheadWindowBytes ?? (512 * 1024 * 1024)
            let pinAheadBytes = networkPolicy?.activeStreamingPinAheadBytes ?? (128 * 1024 * 1024)
            let concurrency = max(1, networkPolicy?.activeStreamingConcurrency ?? 4)
            let aheadChunks = max(1, Int((aheadWindowBytes + DiskChunkCache.chunkSizeBytes - 1) / DiskChunkCache.chunkSizeBytes))
            let pinChunks = max(1, Int((pinAheadBytes + DiskChunkCache.chunkSizeBytes - 1) / DiskChunkCache.chunkSizeBytes))

            var orderedOffsets: [Int64] = []
            var seen = Set<Int64>()

            // 1. Prioritize post-OP skip landing zone (3 MB) while playhead is before OP end
            if currentOpEndMs > currentPlayheadMs + 4_000 && effectiveDur > 0 {
                let opByte = DiskChunkCache.resolveByteOffset(
                    videoIndex: idx,
                    positionMs: currentOpEndMs,
                    durationMs: effectiveDur,
                    totalLength: session.totalLength
                )
                let opStart = DiskChunkCache.alignChunkStart(opByte)
                for step in 0..<3 {
                    let offset = opStart + Int64(step) * DiskChunkCache.chunkSizeBytes
                    if offset < session.totalLength && seen.insert(offset).inserted {
                        orderedOffsets.append(offset)
                    }
                }
            }

            // 2. Dynamic sliding ahead window right from the current playhead frontier
            let anchorOffset = computeAnchorChunkOffset(totalLength: session.totalLength, videoIndex: idx, durationMs: effectiveDur)
            let shouldRefreshPins = lastPinnedAnchorOffset < 0 ||
                abs(anchorOffset - lastPinnedAnchorOffset) >= Self.pinReapplyStepBytes
            var pinOffsets: [Int64] = []
            if shouldRefreshPins {
                pinOffsets.reserveCapacity(pinChunks)
            }

            for step in 0..<aheadChunks {
                let offset = anchorOffset + Int64(step) * DiskChunkCache.chunkSizeBytes
                guard offset < session.totalLength else { break }
                if shouldRefreshPins && step < pinChunks {
                    pinOffsets.append(offset)
                }
                if seen.insert(offset).inserted {
                    orderedOffsets.append(offset)
                }
            }

            if shouldRefreshPins && !pinOffsets.isEmpty {
                lastPinnedAnchorOffset = anchorOffset
                await diskCache.markHotWindow(cacheKey: session.cacheKey, offsets: pinOffsets)
            }

            let candidates = await diskCache.missingChunkOffsets(cacheKey: session.cacheKey, offsets: orderedOffsets)
            if candidates.isEmpty {
                await waitForRetry(ms: 800, revision: before, sessionId: sessionId)
                continue
            }

            // Fetch up to `concurrency` chunks concurrently across ranked mirrors
            let batch = Array(candidates.prefix(concurrency))
            let fetched = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
                for offset in batch {
                    group.addTask {
                        await self.getOrFetchChunk(session: session, chunkOffset: offset) != nil
                    }
                }
                var anySuccess = false
                for await success in group { anySuccess = anySuccess || success }
                return anySuccess
            }
            if fetched || before != seekRevision {
                backoffMs = 450
            } else {
                await waitForRetry(ms: backoffMs, revision: before, sessionId: sessionId)
                backoffMs = min(10_000, backoffMs * 2)
            }
        }
    }

    private func waitForRetry(ms: Int, revision: UInt64, sessionId: String) async {
        guard !Task.isCancelled, !isPausedForBackground,
              revision == seekRevision, activeSession?.sessionId == sessionId else { return }
        let sleep = Task { try? await Task.sleep(for: .milliseconds(ms)); return () }
        retrySleep = sleep
        await sleep.value
        if activeSession?.sessionId == sessionId { retrySleep = nil }
    }

    private func computeAnchorChunkOffset(totalLength: Int64, videoIndex: EpisodeVideoIndex?, durationMs: Int64) -> Int64 {
        let est = DiskChunkCache.resolveByteOffset(
            videoIndex: videoIndex,
            positionMs: currentPlayheadMs,
            durationMs: durationMs,
            totalLength: totalLength
        )
        return DiskChunkCache.alignChunkStart(est)
    }
}

private final class ProbeRaceState: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var completed = false
    private let continuation: CheckedContinuation<Void, Never>

    init(remaining: Int, continuation: CheckedContinuation<Void, Never>) {
        self.remaining = remaining
        self.continuation = continuation
    }

    func finishNow() {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        continuation.resume()
    }

    func decrementAndFinishIfZero() {
        lock.lock()
        remaining -= 1
        let shouldFinish = remaining <= 0 && !completed
        if shouldFinish { completed = true }
        lock.unlock()
        if shouldFinish {
            continuation.resume()
        }
    }
}
