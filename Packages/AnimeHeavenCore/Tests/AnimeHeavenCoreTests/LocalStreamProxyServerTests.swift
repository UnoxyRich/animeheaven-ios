import Foundation
import Network
import Testing
@testable import AnimeHeavenCore

private final class TestOnceFlag: @unchecked Sendable {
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

private final class TinyMockHttpServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "me.animeheaven.ios.test.mockhttp")
    private let handler: @Sendable (String) -> Data
    public let port: UInt16

    init(allowReuse: Bool = true, preferredPort: UInt16? = nil, handler: @escaping @Sendable (String) -> Data) async throws {
        self.handler = handler
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = allowReuse
        let nwPort: NWEndpoint.Port = preferredPort.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        let listener = try NWListener(using: params)
        self.listener = listener

        let q = self.queue
        listener.newConnectionHandler = { [handler] conn in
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
            let once = TestOnceFlag()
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

    func stop() {
        listener.cancel()
    }
}

@Suite("LocalStreamProxyServer")
struct LocalStreamProxyServerTests {

    @Test func proxyServesHttp206PartialRangeFromDiskChunkCache() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ah-proxy-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = DiskChunkCache(rootDirectory: tempDir, maxCacheBytes: 16 * 1024 * 1024)
        let booster = StreamingChunkBooster(diskCache: cache)
        let proxy = LocalStreamProxyServer(booster: booster)
        defer { Task { await proxy.stop() } }

        let chunkSize = Int(DiskChunkCache.chunkSizeBytes)
        let chunk0 = Data((0..<chunkSize).map { UInt8($0 % 251) })
        let chunk1 = Data((0..<chunkSize).map { UInt8(($0 + 77) % 251) })
        let totalLength = Int64(chunk0.count + chunk1.count)
        let cacheKey = "ep:test123:\(totalLength)"

        await cache.writeChunk(cacheKey: cacheKey, chunkOffset: 0, data: chunk0)
        await cache.writeChunk(cacheKey: cacheKey, chunkOffset: DiskChunkCache.chunkSizeBytes, data: chunk1)

        let session = StreamSessionDescriptor(
            sessionId: "sess1",
            cacheKey: cacheKey,
            episodeKey: "test123",
            mirrors: ["https://unused.local/video.mp4"],
            totalLength: totalLength
        )
        let localURL = try await proxy.registerSession(session)

        // 1. Cross-chunk Range GET (spans end of chunk 0 into start of chunk 1)
        let rangeStart = chunkSize - 16
        let rangeEnd = chunkSize + 31
        var rangeReq = URLRequest(url: localURL)
        rangeReq.setValue("bytes=\(rangeStart)-\(rangeEnd)", forHTTPHeaderField: "Range")

        let (data, response) = try await URLSession.shared.data(for: rangeReq)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 206)
        #expect(http.value(forHTTPHeaderField: "Content-Range") == "bytes \(rangeStart)-\(rangeEnd)/\(totalLength)")
        #expect(data.count == 48)

        var expected = Data()
        expected.append(chunk0.subdata(in: (chunkSize - 16)..<chunkSize))
        expected.append(chunk1.subdata(in: 0..<32))
        #expect(data == expected)

        // 2. HEAD probe returns exact headers and 0 body bytes
        var headReq = URLRequest(url: localURL)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await URLSession.shared.data(for: headReq)
        let headHttp = try #require(headResp as? HTTPURLResponse)
        #expect(headHttp.statusCode == 200)
        #expect(headHttp.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(headHttp.value(forHTTPHeaderField: "Content-Length") == "\(totalLength)")
        #expect(headData.isEmpty)

        // 3. Invalid token returns 403 Forbidden
        let badURL = URL(string: "http://127.0.0.1:\(localURL.port ?? 0)/stream/wrongtoken/sess1.mp4")!
        let (_, badResp) = try await URLSession.shared.data(from: badURL)
        let badHttp = try #require(badResp as? HTTPURLResponse)
        #expect(badHttp.statusCode == 403)

        var unsupported = URLRequest(url: localURL)
        unsupported.httpMethod = "POST"
        let (_, postResponse) = try await URLSession.shared.data(for: unsupported)
        let post = try #require(postResponse as? HTTPURLResponse)
        #expect(post.statusCode == 405)
        #expect(post.value(forHTTPHeaderField: "Allow") == "GET, HEAD")
    }

    @Test func listenerDeathRecoveryReusesSamePortAndFallsBackToNewPort() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ah-proxy-health-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = DiskChunkCache(rootDirectory: tempDir, maxCacheBytes: 16 * 1024 * 1024)
        let booster = StreamingChunkBooster(diskCache: cache)
        let proxy = LocalStreamProxyServer(booster: booster)
        defer { Task { await proxy.stop() } }

        let chunkSize = Int(DiskChunkCache.chunkSizeBytes)
        let chunk0 = Data(repeating: 0x42, count: chunkSize)
        let cacheKey = "ep:health:\(chunkSize)"
        await cache.writeChunk(cacheKey: cacheKey, chunkOffset: 0, data: chunk0)

        let session = StreamSessionDescriptor(
            sessionId: "health1",
            cacheKey: cacheKey,
            episodeKey: "health",
            mirrors: ["https://unused.local/v.mp4"],
            totalLength: Int64(chunkSize)
        )
        let localURL = try await proxy.registerSession(session)
        let initialPort = UInt16(try #require(localURL.port))

        // Healthy while running
        let status1 = try await proxy.ensureHealthy()
        #expect(status1 == .healthy(port: initialPort))

        // Simulate OS socket reclamation on background suspension -> same port rebind
        await proxy.simulateListenerDeathForTesting()
        let status2 = try await proxy.ensureHealthy()
        #expect(status2 == .restartedSamePort(port: initialPort))

        // Existing URL continues serving immediately!
        var req = URLRequest(url: localURL)
        req.setValue("bytes=0-15", forHTTPHeaderField: "Range")
        let (data, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 206)
        #expect(data == Data(repeating: 0x42, count: 16))

        // Simulate death while another socket holds the old port exclusively -> falls back to new port
        await proxy.simulateListenerDeathForTesting()
        let blocker = try await TinyMockHttpServer(allowReuse: false, preferredPort: initialPort) { _ in
            Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8)
        }
        defer { blocker.stop() }

        let status3 = try await proxy.ensureHealthy()
        if case .restartedNewPort(let newPort) = status3 {
            #expect(newPort != initialPort && newPort > 0)
            let reboundURL = try #require(await proxy.url(forSessionId: "health1"))
            #expect(reboundURL.port == Int(newPort))
            var req2 = URLRequest(url: reboundURL)
            req2.setValue("bytes=0-15", forHTTPHeaderField: "Range")
            let (data2, resp2) = try await URLSession.shared.data(for: req2)
            #expect((resp2 as? HTTPURLResponse)?.statusCode == 206)
            #expect(data2 == Data(repeating: 0x42, count: 16))
        } else {
            // If OS allowed reuse on loopback, verify restartedSamePort still serves cleanly
            #expect(status3 == .restartedSamePort(port: initialPort))
        }
    }

    @Test func forwardToMirrorFailsOverAcrossMirrorsAndHotSwapsInPlace() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ah-proxy-fwd-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data((0..<16_384).map { UInt8($0 % 251) })
        let deadServer = try await TinyMockHttpServer { _ in
            Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        defer { deadServer.stop() }

        let healthyServer = try await TinyMockHttpServer { _ in
            var resp = Data("HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n".utf8)
            resp.append(payload)
            return resp
        }
        defer { healthyServer.stop() }

        let cache = DiskChunkCache(rootDirectory: tempDir, maxCacheBytes: 16 * 1024 * 1024)
        let booster = StreamingChunkBooster(diskCache: cache)
        let proxy = LocalStreamProxyServer(booster: booster)
        await proxy.setAllowInsecureLoopbackMirrorsForTesting(true)
        defer { Task { await proxy.stop() } }

        let deadUrl = "http://127.0.0.1:\(deadServer.port)/v.mp4"
        let healthyUrl = "http://127.0.0.1:\(healthyServer.port)/v.mp4"

        // 1. Multi-mirror forwardToMirror failover (deadServer -> healthyServer)
        let session = StreamSessionDescriptor(
            sessionId: "fwd1",
            cacheKey: deadUrl,
            episodeKey: "ep_fwd",
            mirrors: [deadUrl, healthyUrl],
            totalLength: -1,
            preferExplicitOrder: true
        )
        let localURL = try await proxy.registerSession(session)
        let (data, resp) = try await URLSession.shared.data(from: localURL)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        #expect(data == payload)

        // 2. Live in-place mirror hot-swap on existing session
        let singleDeadSession = StreamSessionDescriptor(
            sessionId: "hotswap1",
            cacheKey: deadUrl,
            episodeKey: "ep_hs",
            mirrors: [deadUrl],
            totalLength: -1,
            preferExplicitOrder: true
        )
        let hsURL = try await proxy.registerSession(singleDeadSession)
        await proxy.updateSessionMirrors(sessionId: "hotswap1", mirrors: [healthyUrl])
        let (hsData, hsResp) = try await URLSession.shared.data(from: hsURL)
        #expect((hsResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(hsData == payload)
    }

    @Test func openEndedRangeStreamSurvivesPausePastTenSecondsWithoutTimeoutKill() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ah-proxy-pause-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = DiskChunkCache(rootDirectory: tempDir, maxCacheBytes: 16 * 1024 * 1024)
        let booster = StreamingChunkBooster(diskCache: cache)
        let proxy = LocalStreamProxyServer(booster: booster)
        defer { Task { await proxy.stop() } }

        let chunkSize = Int(DiskChunkCache.chunkSizeBytes)
        let chunkCount = 4
        var expectedBody = Data()
        expectedBody.reserveCapacity(chunkSize * chunkCount)
        let totalLength = Int64(chunkSize * chunkCount)
        let cacheKey = "ep:pause:\(totalLength)"
        for i in 0..<chunkCount {
            let chunk = Data(repeating: UInt8(0x10 + i), count: chunkSize)
            expectedBody.append(chunk)
            await cache.writeChunk(cacheKey: cacheKey, chunkOffset: Int64(i) * DiskChunkCache.chunkSizeBytes, data: chunk)
        }

        let localURL = try await proxy.registerSession(StreamSessionDescriptor(
            sessionId: "pause1",
            cacheKey: cacheKey,
            episodeKey: "pause",
            mirrors: ["https://unused.local/v.mp4"],
            totalLength: totalLength
        ))

        let port = NWEndpoint.Port(rawValue: UInt16(try #require(localURL.port)))!
        let conn = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        let q = DispatchQueue(label: "me.animeheaven.ios.test.pauseclient")
        conn.start(queue: q)
        defer { conn.cancel() }

        let rawReq = "GET \(localURL.path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\nConnection: close\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(rawReq.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }

        // Read first fragment (headers + initial bytes), then pause > 10s (11.2s) to prove backpressure doesn't kill stream!
        var received = Data()
        let firstChunk: Data = await withCheckedContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                cont.resume(returning: data ?? Data())
            }
        }
        received.append(firstChunk)
        #expect(!firstChunk.isEmpty)

        try await Task.sleep(for: .milliseconds(11_200))

        while true {
            let (chunk, isComplete): (Data?, Bool) = await withCheckedContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                    if error != nil {
                        cont.resume(returning: (nil, true))
                    } else {
                        cont.resume(returning: (data, complete))
                    }
                }
            }
            if let chunk, !chunk.isEmpty {
                received.append(chunk)
            }
            if isComplete || chunk == nil {
                break
            }
        }

        let headerEnd = try #require(received.range(of: Data("\r\n\r\n".utf8)))
        let headerText = String(data: received[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
        #expect(headerText.contains("206 Partial Content"))
        let body = Data(received[headerEnd.upperBound...])
        #expect(body.count == expectedBody.count)
        #expect(body == expectedBody)
    }

    @Test func rejectsIncompleteOrMalformedHTTP() {
        #expect(LocalStreamProxyServer.parseHttpRequest(Data("GET / HTTP/1.1\r\n".utf8)) == nil)
        #expect(LocalStreamProxyServer.parseHttpRequest(Data("GET / HTTP/2\r\n\r\n".utf8)) == nil)
        let request = "GET /stream HTTP/1.1\r\nRange: bytes=0-1\r\nRange: bytes=2-3\r\n\r\n"
        #expect(LocalStreamProxyServer.parseHttpRequest(Data(request.utf8)) == nil)
    }

    @Test func byteRangeResolverHandlesOpenEndedSuffixAndInvalidRanges() {
        let open = LocalStreamProxyServer.resolveByteRange(rangeHeader: "bytes=100-", totalLength: 1000)
        #expect(open?.start == 100)
        #expect(open?.end == 999)
        #expect(open?.isPartial == true)

        let suffix = LocalStreamProxyServer.resolveByteRange(rangeHeader: "bytes=-200", totalLength: 1000)
        #expect(suffix?.start == 800)
        #expect(suffix?.end == 999)

        let invalid = LocalStreamProxyServer.resolveByteRange(rangeHeader: "bytes=2000-3000", totalLength: 1000)
        #expect(invalid == nil)
    }
}
