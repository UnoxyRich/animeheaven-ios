import Foundation
import Network
import Testing
@testable import AnimeHeavenCore

private final class MockOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func tryClaim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

private final class RangeMockServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "me.animeheaven.ios.test.rangemock")
    public let port: UInt16

    init(handler: @escaping @Sendable (String) -> Data) async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        let q = self.queue
        listener.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let response = handler(req)
                conn.send(content: response, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }

        self.port = try await withCheckedThrowingContinuation { cont in
            let once = MockOnceFlag()
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    guard once.tryClaim() else { return }
                    let p = listener?.port?.rawValue ?? 0
                    if p > 0 { cont.resume(returning: p) }
                    else { cont.resume(throwing: URLError(.cannotConnectToHost)) }
                case .failed(let err):
                    guard once.tryClaim() else { return }
                    cont.resume(throwing: err)
                case .cancelled:
                    guard once.tryClaim() else { return }
                    cont.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: q)
        }
    }

    func stop() { listener.cancel() }
}

private final class StubGateURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gateResponses: [String] = []
    nonisolated(unsafe) private static var requestCount: Int = 0

    static func configure(responses: [String]) {
        lock.lock()
        gateResponses = responses
        requestCount = 0
        lock.unlock()
    }

    static var totalRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return requestCount
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let html: String
        Self.lock.lock()
        let idx = min(Self.requestCount, max(0, Self.gateResponses.count - 1))
        html = Self.gateResponses.isEmpty ? "" : Self.gateResponses[idx]
        Self.requestCount += 1
        Self.lock.unlock()

        let url = request.url ?? URL(string: "https://animeheaven.me/gate.php")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(html.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("MirrorFailover", .serialized)
struct MirrorFailoverTests {

    @Test func advanceOnErrorExhaustsAfterLastMirror() {
        let q0 = MirrorQueueState(sources: ["https://m1/v.mp4", "https://m2/v.mp4"])
        #expect(q0.currentUrl == "https://m1/v.mp4")
        #expect(q0.displayLabel == "Mirror 1/2")

        let q1 = q0.advanceOnError()
        #expect(q1.currentUrl == "https://m2/v.mp4")
        #expect(!q1.exhausted)

        let q2 = q1.advanceOnError()
        #expect(q2.exhausted)
        #expect(q2.currentUrl == nil)
    }

    @Test func cycleManualWrapsAroundCleanly() {
        let q0 = MirrorQueueState(sources: ["u1", "u2", "u3"])
        let q1 = q0.cycleManual()
        let q2 = q1.cycleManual()
        let q3 = q2.cycleManual()
        #expect(q1.activeIndex == 1)
        #expect(q2.activeIndex == 2)
        #expect(q3.activeIndex == 0)
    }

    @Test func resetRestoresIndexZero() {
        let exhausted = MirrorQueueState(sources: ["u1", "u2"]).advanceOnError().advanceOnError()
        #expect(exhausted.exhausted)
        let reset = exhausted.reset()
        #expect(!reset.exhausted)
        #expect(reset.currentUrl == "u1")
    }

    @Test func boosterBufferedFetchHotSwapsMirrorsOnHttp403() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ah-booster-403-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let chunkSize = Int(DiskChunkCache.chunkSizeBytes) // 1 MB
        let totalLen = Int64(chunkSize * 2)
        let validChunk = Data((0..<chunkSize).map { UInt8(($0 * 7) % 251) })

        let expiredServer = try await RangeMockServer { _ in
            Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        defer { expiredServer.stop() }

        let freshServer = try await RangeMockServer { _ in
            var resp = Data(
                "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nContent-Range: bytes 0-\(chunkSize - 1)/\(totalLen)\r\nContent-Length: \(chunkSize)\r\nConnection: close\r\n\r\n".utf8
            )
            resp.append(validChunk)
            return resp
        }
        defer { freshServer.stop() }

        let cache = DiskChunkCache(rootDirectory: tempDir, maxCacheBytes: 16 * 1024 * 1024)
        let booster = StreamingChunkBooster(diskCache: cache)
        let freshUrl = "http://127.0.0.1:\(freshServer.port)/fresh.mp4"
        await booster.setMirrorsRefreshHandler { _ in [freshUrl] }

        let session = StreamSessionDescriptor(
            sessionId: "s403",
            cacheKey: "ep:ep403:\(totalLen)",
            episodeKey: "ep403",
            mirrors: ["http://127.0.0.1:\(expiredServer.port)/expired.mp4"],
            totalLength: totalLen
        )

        let fetched = await booster.getOrFetchChunk(session: session, chunkOffset: 0)
        #expect(fetched == validChunk)
        #expect(await cache.hasChunk(cacheKey: "ep:ep403:\(totalLen)", chunkOffset: 0))
    }

    @Test @MainActor func playerViewModelSingleMirrorStallForegroundRecoveryAndOfflineReconnect() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ah-pvm-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gateHtml1 = """
        <html><body>
          <div class='linetitle3'><a href='anime.php?a1'>Test Show</a> Episode 1</div>
          <video id='vid'><source src='https://m1.test.cdn/ep1.mp4?t=1'></video>
        </body></html>
        """
        let gateHtml2 = """
        <html><body>
          <div class='linetitle3'><a href='anime.php?a1'>Test Show</a> Episode 1</div>
          <video id='vid'><source src='https://m1.test.cdn/ep1.mp4?t=2'></video>
        </body></html>
        """
        StubGateURLProtocol.configure(responses: [gateHtml1, gateHtml2, gateHtml2])

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [StubGateURLProtocol.self]
        let stubSession = URLSession(configuration: sessionCfg)

        let policy = NetworkPolicy(
            preloadModeProvider: { .aggressive },
            allowLargeCellularBufferProvider: { false },
            startMonitor: false,
            offlineDebounceSeconds: 0.05
        )
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi)]
        )

        let client = AnimeHeavenClient(session: stubSession, networkPolicy: policy)
        let db = try SQLiteDatabase(path: ":memory:")
        let repo = AnimeHeavenRepository(
            client: client,
            database: db,
            networkGenerationProvider: { policy.currentGeneration }
        )
        let suite = "pvm.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let tracker = MirrorHealthTracker()
        let cache = DiskChunkCache(rootDirectory: tempDir, maxCacheBytes: 16 * 1024 * 1024)
        let booster = StreamingChunkBooster(diskCache: cache, mirrorHealthTracker: tracker, networkPolicy: policy)
        let proxy = LocalStreamProxyServer(booster: booster)
        let skipClient = SkipTimesClient(database: db)

        // Pre-warm 2 MB of cached chunks so bindPlaybackURL uses localhost proxy immediately
        let chunkSize = Int(DiskChunkCache.chunkSizeBytes)
        let totalLen = Int64(chunkSize * 2)
        let cacheKey = DiskChunkCache.buildEpisodeCacheKey(episodeKey: "ep1", contentLength: totalLen, fallbackUrl: "https://m1.test.cdn/ep1.mp4?t=1")
        await cache.recordEpisodeLength(episodeKey: "ep1", contentLength: totalLen)
        await cache.writeChunk(cacheKey: cacheKey, chunkOffset: 0, data: Data(repeating: 0xAA, count: chunkSize))
        await cache.writeChunk(cacheKey: cacheKey, chunkOffset: DiskChunkCache.chunkSizeBytes, data: Data(repeating: 0xBB, count: chunkSize))

        let vm = PlayerViewModel(
            animeId: "a1",
            animeTitle: "Test Show",
            coverUrl: "",
            repository: repo,
            settingsStore: settings,
            skipTimesClient: skipClient,
            chunkBooster: booster,
            proxyServer: proxy,
            networkPolicy: policy
        )
        defer {
            vm.shutdown()
            Task { await proxy.stop() }
        }

        vm.loadEpisode(episodeKey: "ep1")
        for _ in 0..<40 where vm.isLoading {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(!vm.isLoading)
        #expect(vm.playbackURL != nil)
        #expect(vm.mirrorState.mirrorCount == 1)

        // 1. Playback starts -> resets attemptedFreshGate & clears reconnecting
        vm.onPlaybackStarted(durationMs: 1_440_000)
        #expect(!vm.isReconnecting)

        // 2. Single-mirror stall recovery refreshes gate and preserves exact timestamp!
        let reqsBeforeStall = StubGateURLProtocol.totalRequests
        vm.onPlaybackStalled(currentPositionMs: 42_000)
        for _ in 0..<40 where vm.isLoading || vm.isReconnecting || StubGateURLProtocol.totalRequests == reqsBeforeStall {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(StubGateURLProtocol.totalRequests > reqsBeforeStall)
        #expect(vm.initialResumePositionMs == 42_000)
        #expect(vm.errorMessage == nil)
        vm.onPlaybackStarted(durationMs: 1_440_000)

        // 3. Foreground return after proxy death resumes cleanly without error
        vm.handleBackgroundEntry(isInPip: false)
        await proxy.simulateListenerDeathForTesting()
        _ = await vm.handleForegroundReturn(currentPositionMs: 50_000, wasPlaying: true, elapsedBackgroundSec: 5)
        #expect(vm.errorMessage == nil)
        #expect(vm.playbackURL != nil)

        // 4. Offline playback error enters non-destructive reconnecting (no fatal errorMessage, no mirror poison),
        //    and auto-recovers at exact timestamp when network comes back online!
        policy.applyPathUpdate(
            isSatisfied: false,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: []
        )
        for _ in 0..<40 where policy.isConnected {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(!policy.isConnected)

        let reqsBeforeOffline = StubGateURLProtocol.totalRequests
        vm.onPlaybackError(resumeFromMs: 55_000)
        #expect(vm.isReconnecting)
        #expect(vm.errorMessage == nil)

        // Come back online -> PlayerViewModel automatically recovers at 55_000!
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi)]
        )
        for _ in 0..<40 where vm.isReconnecting || vm.isLoading || StubGateURLProtocol.totalRequests == reqsBeforeOffline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(!vm.isReconnecting)
        #expect(vm.errorMessage == nil)
        #expect(vm.initialResumePositionMs == 55_000)
        #expect(StubGateURLProtocol.totalRequests > reqsBeforeOffline)

        // Seeking to the beginning remains at zero after a retry, not the old playhead.
        vm.onPlayheadTick(positionMs: 0, durationMs: 1_440_000)
        vm.retryCurrentEpisode()
        for _ in 0..<40 where vm.isLoading {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(vm.initialResumePositionMs == 0)
    }
}
