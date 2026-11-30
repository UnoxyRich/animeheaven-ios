import Foundation
import Network

public enum ProxyHealthStatus: Sendable, Equatable {
    case healthy(port: UInt16)
    case restartedSamePort(port: UInt16)
    case restartedNewPort(port: UInt16)

    public var port: UInt16 {
        switch self {
        case .healthy(let port), .restartedSamePort(let port), .restartedNewPort(let port):
            return port
        }
    }
}

private enum UpstreamForwardEvent: Sendable {
    case response(HTTPURLResponse)
    case chunk(Data)
}

/// Buffered `URLSessionDataDelegate` adapter for `forwardToMirror`, avoiding byte-by-byte `AsyncBytes`.
private final class UpstreamForwardDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [Int: AsyncThrowingStream<UpstreamForwardEvent, Error>.Continuation] = [:]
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
        let active = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for cont in active { cont.finish(throwing: CancellationError()) }
        session.invalidateAndCancel()
    }

    func stream(for request: URLRequest) -> (task: URLSessionDataTask, events: AsyncThrowingStream<UpstreamForwardEvent, Error>) {
        let task = session.dataTask(with: request)
        let taskId = task.taskIdentifier
        let stream = AsyncThrowingStream<UpstreamForwardEvent, Error>(bufferingPolicy: .unbounded) { continuation in
            self.lock.lock()
            self.continuations[taskId] = continuation
            self.lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.lock.lock()
                self?.continuations.removeValue(forKey: taskId)
                self?.lock.unlock()
                task.cancel()
            }
            task.resume()
        }
        return (task, stream)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(taskId: dataTask.taskIdentifier, error: URLError(.badServerResponse))
            return
        }
        let status = http.statusCode
        let type = (http.mimeType ?? "").lowercased()
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        let validStatus = (status == 200 || status == 206 || status == 416)
        let validContent = (encoding == nil || encoding == "identity") &&
            (status == 416 || (!type.hasPrefix("text/") && !type.contains("html") && !type.contains("json")))
        guard validStatus && validContent else {
            completionHandler(.cancel)
            finish(taskId: dataTask.taskIdentifier, error: URLError(.badServerResponse))
            return
        }
        lock.lock()
        let cont = continuations[dataTask.taskIdentifier]
        lock.unlock()
        cont?.yield(.response(http))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        let cont = continuations[dataTask.taskIdentifier]
        lock.unlock()
        cont?.yield(.chunk(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(taskId: task.taskIdentifier, error: error)
    }

    private func finish(taskId: Int, error: Error?) {
        lock.lock()
        let cont = continuations.removeValue(forKey: taskId)
        lock.unlock()
        if let error {
            cont?.finish(throwing: error)
        } else {
            cont?.finish()
        }
    }
}

/// Lightweight loopback HTTP/1.1 Range (`206 Partial Content`) proxy bound strictly to `127.0.0.1`.
/// Feeds `AVPlayer` standard MP4 HTTP ranges backed by `DiskChunkCache` + `StreamingChunkBooster`,
/// providing 0 ms cached range hits, parallel multi-mirror fetching, custom `Referer` headers,
/// in-place mirror hot-swapping, suspension survival with same-port rebind, and full compatibility
/// with `AVPictureInPictureController`.
public actor LocalStreamProxyServer {
    private let booster: StreamingChunkBooster
    private let authToken: String
    private let upstreamForwarder: UpstreamForwardDelegate
    private let queue = DispatchQueue(label: "me.animeheaven.ios.streamproxy", qos: .userInitiated)
    private var listener: NWListener?
    private var startTask: Task<UInt16, Error>?
    private var boundPort: UInt16 = 0
    private var preferredPort: UInt16?
    private var isListenerHealthy = false
    private var listenerGeneration: UInt64 = 0
    private var sessions: [String: StreamSessionDescriptor] = [:]
    internal var allowInsecureLoopbackMirrorsForTesting = false

    public init(booster: StreamingChunkBooster) {
        self.booster = booster
        self.authToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 600
        config.waitsForConnectivity = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.httpShouldSetCookies = false
        config.urlCache = nil
        self.upstreamForwarder = UpstreamForwardDelegate(configuration: config)
    }

    deinit {
        startTask?.cancel()
        listener?.cancel()
        upstreamForwarder.invalidate()
    }

    public func flushUpstreamConnections() {
        upstreamForwarder.flushConnections()
    }

    public func ensureHealthy() async throws -> ProxyHealthStatus {
        if let listener, isListenerHealthy, boundPort > 0, listener.state == .ready {
            return .healthy(port: boundPort)
        }
        let previousPort = preferredPort
        let newPort = try await ensureStarted()
        if let previousPort, previousPort > 0 {
            return newPort == previousPort
                ? .restartedSamePort(port: newPort)
                : .restartedNewPort(port: newPort)
        }
        return .healthy(port: newPort)
    }

    public func ensureStarted() async throws -> UInt16 {
        if let listener, isListenerHealthy, boundPort > 0, listener.state == .ready {
            return boundPort
        }
        if let startTask { return try await startTask.value }
        listener?.cancel()
        listener = nil
        boundPort = 0
        isListenerHealthy = false

        let targetPreferredPort = preferredPort
        let task = Task<UInt16, Error> { [weak self] in
            guard let self else { throw CancellationError() }
            if let pref = targetPreferredPort, pref > 0, let nwPort = NWEndpoint.Port(rawValue: pref) {
                if let bound = try? await self.bindListener(port: nwPort) {
                    return bound
                }
                // Brief retry in case the previous socket is still finalizing teardown
                try? await Task.sleep(for: .milliseconds(40))
                if let bound = try? await self.bindListener(port: nwPort) {
                    return bound
                }
            }
            return try await self.bindListener(port: .any)
        }
        startTask = task
        do {
            let port = try await task.value
            startTask = nil
            return port
        } catch {
            startTask = nil
            throw error
        }
    }

    private func bindListener(port: NWEndpoint.Port) async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host.ipv4(.loopback),
            port: port
        )

        let newListener = try NWListener(using: params)
        listenerGeneration &+= 1
        let gen = listenerGeneration
        self.listener = newListener
        self.isListenerHealthy = false

        newListener.newConnectionHandler = { [weak self] connection in
            Task.detached(priority: .userInitiated) {
                if let self { await self.handleConnection(connection) } else { connection.cancel() }
            }
        }

        do {
            let bound = try await startListenerAndMonitor(newListener, generation: gen)
            guard listener === newListener, listenerGeneration == gen else {
                newListener.cancel()
                throw CancellationError()
            }
            boundPort = bound
            preferredPort = bound
            isListenerHealthy = true
            return bound
        } catch {
            if listener === newListener {
                newListener.cancel()
                listener = nil
                boundPort = 0
                isListenerHealthy = false
            }
            throw error
        }
    }

    private func startListenerAndMonitor(_ newListener: NWListener, generation: UInt64) async throws -> UInt16 {
        let queue = self.queue
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resumed = LockedBool()
                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    switch state {
                    case .ready:
                        if resumed.trySetTrue() {
                            if let port = newListener?.port?.rawValue, port > 0 {
                                continuation.resume(returning: port)
                            } else {
                                continuation.resume(throwing: URLError(.cannotConnectToHost))
                            }
                        }
                    case .failed(let error):
                        if resumed.trySetTrue() {
                            continuation.resume(throwing: error)
                        } else if let self {
                            Task { await self.handleListenerTerminated(generation: generation) }
                        }
                    case .cancelled:
                        if resumed.trySetTrue() {
                            continuation.resume(throwing: CancellationError())
                        } else if let self {
                            Task { await self.handleListenerTerminated(generation: generation) }
                        }
                    default:
                        break
                    }
                }
                newListener.start(queue: queue)
            }
        } onCancel: {
            newListener.cancel()
        }
    }

    private func handleListenerTerminated(generation: UInt64) {
        guard listenerGeneration == generation else { return }
        isListenerHealthy = false
        listener?.cancel()
        listener = nil
        boundPort = 0
    }

    internal func simulateListenerDeathForTesting() async {
        listener?.cancel()
        // Allow NWListener's post-startup stateUpdateHandler to deliver .cancelled
        // and finalize socket teardown just like OS background socket reclamation.
        for _ in 0..<25 where isListenerHealthy || listener != nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        listener = nil
        boundPort = 0
        isListenerHealthy = false
    }

    internal func setAllowInsecureLoopbackMirrorsForTesting(_ allowed: Bool) {
        allowInsecureLoopbackMirrorsForTesting = allowed
    }

    public func registerSession(_ session: StreamSessionDescriptor) async throws -> URL {
        let port = try await ensureStarted()
        try Task.checkCancellation()
        guard listener != nil, isListenerHealthy else { throw CancellationError() }
        sessions[session.sessionId] = session
        guard let url = URL(string: "http://127.0.0.1:\(port)/stream/\(authToken)/\(session.sessionId).mp4") else {
            throw AnimeHeavenClientError.invalidURL("localhost proxy URL")
        }
        return url
    }

    public func url(forSessionId sessionId: String) -> URL? {
        guard boundPort > 0, sessions[sessionId] != nil else { return nil }
        return URL(string: "http://127.0.0.1:\(boundPort)/stream/\(authToken)/\(sessionId).mp4")
    }

    public func updateSessionMirrors(sessionId: String, mirrors: [String]) {
        guard !mirrors.isEmpty, let existing = sessions[sessionId] else { return }
        sessions[sessionId] = existing.replacingMirrors(mirrors)
    }

    public func unregisterSession(sessionId: String) {
        sessions.removeValue(forKey: sessionId)
    }

    public func stop() {
        startTask?.cancel()
        startTask = nil
        listenerGeneration &+= 1
        listener?.cancel()
        listener = nil
        boundPort = 0
        preferredPort = nil
        isListenerHealthy = false
        sessions.removeAll()
    }

    private func lookupSession(_ id: String) -> StreamSessionDescriptor? {
        sessions[id]
    }

    private func handleConnection(_ connection: NWConnection) async {
        connection.stateUpdateHandler = { state in
            if case .failed = state {
                connection.cancel()
            }
        }
        connection.start(queue: queue)
        defer {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }

        let headerResult = await receiveHeaderBlock(from: connection)
        if case .tooLarge = headerResult {
            await sendRaw("HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection)
            return
        }
        guard case let .complete(requestData) = headerResult, let parsed = Self.parseHttpRequest(requestData) else {
            await sendRaw("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection)
            return
        }
        guard parsed.method == "GET" || parsed.method == "HEAD" else {
            await sendRaw("HTTP/1.1 405 Method Not Allowed\r\nAllow: GET, HEAD\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection)
            return
        }

        let expectedPrefix = "/stream/\(authToken)/"
        guard parsed.path.hasPrefix(expectedPrefix), parsed.path.hasSuffix(".mp4") else {
            await sendRaw("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection)
            return
        }

        let startDrop = parsed.path.dropFirst(expectedPrefix.count)
        let sessionId = String(startDrop.dropLast(4))
        guard let session = lookupSession(sessionId) else {
            await sendRaw("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection)
            return
        }
        if session.totalLength <= 0 {
            await forwardToMirror(session: session, request: parsed, on: connection)
            return
        }

        let total = session.totalLength
        let rangeResult = Self.resolveByteRange(rangeHeader: parsed.rangeHeader, totalLength: total)
        guard let (rangeStart, rangeEnd, isPartial) = rangeResult else {
            await sendRaw(
                "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(total)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                on: connection
            )
            return
        }

        let contentLength = rangeEnd - rangeStart + 1
        let statusLine = isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
        var header = "\(statusLine)\r\n"
        header += "Content-Type: video/mp4\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        if isPartial {
            header += "Content-Range: bytes \(rangeStart)-\(rangeEnd)/\(total)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        guard await sendData(Data(header.utf8), on: connection) else { return }
        if parsed.method == "HEAD" { return }

        var cursor = rangeStart
        while cursor <= rangeEnd {
            if Task.isCancelled { return }
            let liveSession = lookupSession(sessionId) ?? session
            let chunkStart = DiskChunkCache.alignChunkStart(cursor)
            guard let chunkData = await booster.getOrFetchChunk(session: liveSession, chunkOffset: chunkStart) else {
                return
            }
            let sliceStart = Int(cursor - chunkStart)
            guard sliceStart < chunkData.count else { return }
            let remainingInRequest = Int(rangeEnd - cursor + 1)
            let availableInChunk = chunkData.count - sliceStart
            let bytesToSend = min(remainingInRequest, availableInChunk)
            let slice = chunkData[sliceStart..<(sliceStart + bytesToSend)]
            guard await sendData(slice, on: connection) else { return }
            cursor += Int64(bytesToSend)
        }
    }

    /// Mirrors without verified range metadata still need a Referer. Stream them directly
    /// with multi-mirror failover and buffered delegate streaming, without writing unverified
    /// bytes to the shared episode cache.
    private func forwardToMirror(
        session: StreamSessionDescriptor, request: ParsedHttpRequest, on connection: NWConnection
    ) async {
        if let range = request.rangeHeader, !range.lowercased().hasPrefix("bytes=") || range.contains(",") {
            await sendRaw("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection)
            return
        }
        let orderedMirrors = session.preferExplicitOrder
            ? session.mirrors
            : booster.mirrorHealthTracker.rankMirrors(session.mirrors)

        var headersSent = false
        for mirror in orderedMirrors {
            if Task.isCancelled { return }
            guard let url = URL(string: mirror), let host = url.host, !host.isEmpty else { continue }
            let scheme = url.scheme?.lowercased()
            let isAllowedScheme = scheme == "https" ||
                (allowInsecureLoopbackMirrorsForTesting && scheme == "http" && (host == "127.0.0.1" || host == "localhost"))
            guard isAllowedScheme else { continue }

            var upstream = URLRequest(url: url)
            upstream.httpMethod = request.method
            upstream.setValue(request.rangeHeader, forHTTPHeaderField: "Range")
            upstream.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            upstream.setValue(AnimeHeavenClient.userAgent, forHTTPHeaderField: "User-Agent")
            upstream.setValue("\(AnimeHeavenClient.baseURL)/", forHTTPHeaderField: "Referer")

            let (task, events) = upstreamForwarder.stream(for: upstream)
            defer { task.cancel() }

            do {
                for try await event in events {
                    if Task.isCancelled { return }
                    switch event {
                    case .response(let http):
                        let status: String
                        switch http.statusCode {
                        case 200: status = "200 OK"
                        case 206: status = "206 Partial Content"
                        case 416: status = "416 Range Not Satisfiable"
                        default: throw URLError(.badServerResponse)
                        }
                        var header = "HTTP/1.1 \(status)\r\nContent-Type: video/mp4\r\nConnection: close\r\n"
                        for field in ["Content-Length", "Content-Range", "Accept-Ranges"] {
                            if let value = http.value(forHTTPHeaderField: field), !value.contains("\r"), !value.contains("\n") {
                                header += "\(field): \(value)\r\n"
                            }
                        }
                        headersSent = true
                        guard await sendData(Data((header + "\r\n").utf8), on: connection) else { return }
                        if request.method == "HEAD" { return }
                    case .chunk(let chunk):
                        guard await sendData(chunk, on: connection) else { return }
                    }
                }
                if headersSent { return }
            } catch {
                if headersSent { return }
                booster.mirrorHealthTracker.recordFailure(url: mirror)
                continue
            }
        }

        if !headersSent {
            await sendRaw("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection)
        }
    }

    private static let maxHeaderBytes = 16 * 1024
    private enum HeaderRead { case complete(Data), incomplete, tooLarge }

    private func receiveHeaderBlock(from connection: NWConnection) async -> HeaderRead {
        let timeout = Self.startHeaderTimeout(on: connection)
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            await readHeader(from: connection)
        } onCancel: {
            connection.cancel()
        }
    }

    private func readHeader(from connection: NWConnection) async -> HeaderRead {
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        while buffer.count < Self.maxHeaderBytes {
            let chunk: Data? = await withCheckedContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    cont.resume(returning: data.flatMap { $0.isEmpty ? nil : $0 })
                }
            }
            guard let chunk else { return .incomplete }
            buffer.append(chunk)
            if let end = buffer.range(of: delimiter)?.upperBound {
                return end <= Self.maxHeaderBytes ? .complete(Data(buffer.prefix(end))) : .tooLarge
            }
        }
        return .tooLarge
    }

    private func sendRaw(_ text: String, on connection: NWConnection) async {
        _ = await sendData(Data(text.utf8), on: connection)
    }

    /// Sends body/header data without a wall-clock timeout so pausing playback or TCP backpressure
    /// from AVPlayer never kills an active HTTP 206 response. Peer disconnects or `.failed` states
    /// still complete immediately with an error.
    private func sendData(_ data: Data, on connection: NWConnection) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                connection.send(content: data, completion: .contentProcessed { error in
                    cont.resume(returning: error == nil)
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func startHeaderTimeout(on connection: NWConnection) -> Task<Void, Never> {
        Task.detached {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            connection.cancel()
        }
    }

    internal struct ParsedHttpRequest: Sendable {
        let method: String
        let path: String
        let rangeHeader: String?
    }

    internal static func parseHttpRequest(_ data: Data) -> ParsedHttpRequest? {
        guard data.count <= maxHeaderBytes, let text = String(data: data, encoding: .utf8),
              text.hasSuffix("\r\n\r\n") else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { return nil }
        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, parts[1].hasPrefix("/"),
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return nil }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?").first.map(String.init) ?? rawTarget

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return nil }
            let name = line[..<colon].lowercased()
            if name == "range" {
                guard rangeHeader == nil else { return nil }
                rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return ParsedHttpRequest(method: method, path: path, rangeHeader: rangeHeader)
    }

    internal static func resolveByteRange(
        rangeHeader: String?,
        totalLength: Int64
    ) -> (start: Int64, end: Int64, isPartial: Bool)? {
        guard totalLength > 0 else { return nil }
        guard let rangeHeader else { return (0, totalLength - 1, false) }
        guard rangeHeader.lowercased().hasPrefix("bytes="), !rangeHeader.contains(",") else { return nil }
        let spec = String(rangeHeader.dropFirst(6))
        let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let startStr = bounds[0].trimmingCharacters(in: .whitespaces)
        let endStr = bounds[1].trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            // Suffix range: bytes=-N
            guard let suffix = Int64(endStr), suffix > 0 else { return nil }
            let start = max(0, totalLength - suffix)
            return (start, totalLength - 1, true)
        }

        guard let start = Int64(startStr), start >= 0, start < totalLength else { return nil }
        let end: Int64
        if endStr.isEmpty {
            end = totalLength - 1
        } else if let parsedEnd = Int64(endStr) {
            end = min(totalLength - 1, parsedEnd)
        } else {
            return nil
        }
        guard start <= end else { return nil }
        return (start, end, true)
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func trySetTrue() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}
