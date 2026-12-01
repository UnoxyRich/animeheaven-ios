import Foundation
import Network

public enum NetworkInterfaceKind: String, Sendable, Equatable, Hashable {
    case wifi
    case wiredEthernet
    case cellular
    case vpn
    case other
    case none
}

public struct NetworkSnapshot: Sendable, Equatable {
    public let isConnected: Bool
    public let requiresConnection: Bool
    public let isMetered: Bool
    public let isVpn: Bool
    public let interfaceKind: NetworkInterfaceKind
    public let interfaceSignature: String
    public let generation: UInt64

    public init(
        isConnected: Bool = true,
        requiresConnection: Bool = false,
        isMetered: Bool = false,
        isVpn: Bool = false,
        interfaceKind: NetworkInterfaceKind = .wifi,
        interfaceSignature: String = "",
        generation: UInt64 = 0
    ) {
        self.isConnected = isConnected
        self.requiresConnection = requiresConnection
        self.isMetered = isMetered
        self.isVpn = isVpn
        self.interfaceKind = interfaceKind
        self.interfaceSignature = interfaceSignature
        self.generation = generation
    }
}

public struct NetworkTransition: Sendable, Equatable {
    public let snapshot: NetworkSnapshot
    public let routeChanged: Bool
    public let cameOnline: Bool
    public let becameUnmetered: Bool
    public let becameMetered: Bool

    public init(
        snapshot: NetworkSnapshot,
        routeChanged: Bool,
        cameOnline: Bool,
        becameUnmetered: Bool,
        becameMetered: Bool
    ) {
        self.snapshot = snapshot
        self.routeChanged = routeChanged
        self.cameOnline = cameOnline
        self.becameUnmetered = becameUnmetered
        self.becameMetered = becameMetered
    }
}

internal struct RawNetworkInterface: Sendable, Equatable {
    let name: String
    let typeLabel: String
    let kind: NetworkInterfaceKind
}

/// Tracks full network path snapshots, interface/VPN route generations, 1.2s offline handoff
/// debouncing, and Wi-Fi vs metered cellular buffering policies reactively via `NWPathMonitor`.
public final class NetworkPolicy: @unchecked Sendable {
    public static let defaultOfflineDebounceSeconds: Double = 1.2

    private let monitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "me.animeheaven.ios.networkpolicy", qos: .userInitiated)
    private let lock = NSLock()

    private var _snapshot: NetworkSnapshot = NetworkSnapshot()
    private var _hasReceivedInitialPath: Bool = false
    private var _isInHandoff: Bool = false
    private var _onlineRecoveryTick: UInt64 = 0
    private var _offlineDebounceToken: UInt64 = 0
    private var _offlineDebounceTask: Task<Void, Never>?

    private var unmeteredContinuations: [UUID: AsyncStream<Bool>.Continuation] = [:]
    private var transitionContinuations: [UUID: AsyncStream<NetworkTransition>.Continuation] = [:]
    private var connectedWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var initialPathWaiters: [UUID: CheckedContinuation<NetworkSnapshot, Never>] = [:]

    private let preloadModeProvider: @Sendable () -> PreloadMode
    private let allowLargeCellularBufferProvider: @Sendable () -> Bool
    private let offlineDebounceSeconds: Double

    public init(
        preloadModeProvider: @escaping @Sendable () -> PreloadMode,
        allowLargeCellularBufferProvider: @escaping @Sendable () -> Bool = { false },
        startMonitor: Bool = true,
        offlineDebounceSeconds: Double = defaultOfflineDebounceSeconds
    ) {
        self.preloadModeProvider = preloadModeProvider
        self.allowLargeCellularBufferProvider = allowLargeCellularBufferProvider
        self.offlineDebounceSeconds = max(0, offlineDebounceSeconds)

        if startMonitor {
            let pathMonitor = NWPathMonitor()
            self.monitor = pathMonitor
            pathMonitor.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                let interfaces = path.availableInterfaces.map { iface -> RawNetworkInterface in
                    let lowerName = iface.name.lowercased()
                    let isVpnName = lowerName.hasPrefix("utun") || lowerName.hasPrefix("ipsec") || lowerName.hasPrefix("ppp")
                    let kind: NetworkInterfaceKind
                    let typeLabel: String
                    switch iface.type {
                    case .wifi:
                        kind = isVpnName ? .vpn : .wifi
                        typeLabel = "wifi"
                    case .wiredEthernet:
                        kind = isVpnName ? .vpn : .wiredEthernet
                        typeLabel = "eth"
                    case .cellular:
                        kind = isVpnName ? .vpn : .cellular
                        typeLabel = "cell"
                    case .loopback:
                        kind = .other
                        typeLabel = "lo"
                    case .other:
                        kind = .vpn
                        typeLabel = "other"
                    @unknown default:
                        kind = isVpnName ? .vpn : .other
                        typeLabel = "unk"
                    }
                    return RawNetworkInterface(name: iface.name, typeLabel: typeLabel, kind: kind)
                }
                self.applyPathUpdate(
                    isSatisfied: path.status == .satisfied,
                    requiresConnection: path.status == .requiresConnection,
                    isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained,
                    interfaces: interfaces
                )
            }
            pathMonitor.start(queue: monitorQueue)
        } else {
            self.monitor = nil
        }
    }

    deinit {
        monitor?.cancel()
        lock.lock()
        _offlineDebounceToken &+= 1
        _offlineDebounceTask?.cancel()
        _offlineDebounceTask = nil
        let unmetered = Array(unmeteredContinuations.values)
        unmeteredContinuations.removeAll()
        let transitions = Array(transitionContinuations.values)
        transitionContinuations.removeAll()
        let waiters = Array(connectedWaiters.values)
        connectedWaiters.removeAll()
        let pathWaiters = Array(initialPathWaiters.values)
        initialPathWaiters.removeAll()
        let snap = _snapshot
        lock.unlock()
        for cont in unmetered { cont.finish() }
        for cont in transitions { cont.finish() }
        for waiter in waiters { waiter.resume(returning: false) }
        for waiter in pathWaiters { waiter.resume(returning: snap) }
    }

    internal func applyPathUpdate(
        isSatisfied: Bool,
        requiresConnection: Bool,
        isExpensive: Bool,
        isConstrained: Bool,
        interfaces: [RawNetworkInterface]
    ) {
        let sortedIfaces = interfaces.sorted {
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.typeLabel < $1.typeLabel
        }
        let isVpn = sortedIfaces.contains {
            $0.kind == .vpn || $0.kind == .other ||
                $0.name.lowercased().hasPrefix("utun") ||
                $0.name.lowercased().hasPrefix("ipsec")
        }
        let hasCellular = sortedIfaces.contains { $0.kind == .cellular }
        // availableInterfaces can contain alternatives, not just the interface carrying
        // traffic. In particular, Wi-Fi's presence does not make a VPN over a cellular or
        // personal-hotspot path unmetered. Respect the system's cost and Low Data flags.
        let metered = isExpensive || isConstrained

        let interfaceKind: NetworkInterfaceKind
        if !isSatisfied {
            interfaceKind = .none
        } else if isVpn {
            interfaceKind = .vpn
        } else if sortedIfaces.contains(where: { $0.kind == .wiredEthernet }) {
            interfaceKind = .wiredEthernet
        } else if sortedIfaces.contains(where: { $0.kind == .wifi }) {
            interfaceKind = .wifi
        } else if hasCellular {
            interfaceKind = .cellular
        } else if !sortedIfaces.isEmpty {
            interfaceKind = .other
        } else {
            interfaceKind = .none
        }

        let statusTag = isSatisfied ? "sat" : (requiresConnection ? "req" : "unsat")
        let ifacePart = sortedIfaces.map { "\($0.name):\($0.typeLabel)" }.joined(separator: ",")
        let signature = "\(ifacePart)|exp=\(isExpensive ? 1 : 0)|con=\(isConstrained ? 1 : 0)|st=\(statusTag)"

        if !isSatisfied {
            handleUnsatisfiedPath(
                requiresConnection: requiresConnection,
                metered: metered,
                signature: signature
            )
            return
        }

        lock.lock()
        _offlineDebounceToken &+= 1
        _offlineDebounceTask?.cancel()
        _offlineDebounceTask = nil
        let wasInHandoff = _isInHandoff
        _isInHandoff = false

        let prev = _snapshot
        let hadInitial = _hasReceivedInitialPath
        _hasReceivedInitialPath = true

        let wasConnected = prev.isConnected
        let wasUnmetered = prev.isConnected && !prev.isMetered
        let isUnmeteredNow = !metered

        let cameOnline = hadInitial && !wasConnected
        let sigChanged = hadInitial && (signature != prev.interfaceSignature)
        let routeChanged = cameOnline || sigChanged || wasInHandoff
        let newGen = routeChanged ? (prev.generation &+ 1) : prev.generation

        if cameOnline || wasInHandoff {
            _onlineRecoveryTick &+= 1
        }

        let newSnap = NetworkSnapshot(
            isConnected: true,
            requiresConnection: false,
            isMetered: metered,
            isVpn: isVpn,
            interfaceKind: interfaceKind,
            interfaceSignature: signature,
            generation: newGen
        )
        _snapshot = newSnap

        let becameUnmetered = hadInitial && !wasUnmetered && isUnmeteredNow
        let becameMetered = hadInitial && metered && (!prev.isMetered || !wasConnected)
        let shouldEmitTransition = routeChanged || becameUnmetered || becameMetered
        let shouldEmitUnmetered = hadInitial && (isUnmeteredNow != wasUnmetered)

        let transitionListeners = shouldEmitTransition ? Array(transitionContinuations.values) : []
        let unmeteredListeners = shouldEmitUnmetered ? Array(unmeteredContinuations.values) : []
        let waiters = Array(connectedWaiters.values)
        connectedWaiters.removeAll()
        let pathWaiters = Array(initialPathWaiters.values)
        initialPathWaiters.removeAll()
        lock.unlock()

        for waiter in pathWaiters {
            waiter.resume(returning: newSnap)
        }
        for waiter in waiters {
            waiter.resume(returning: true)
        }
        if shouldEmitTransition {
            let transition = NetworkTransition(
                snapshot: newSnap,
                routeChanged: routeChanged,
                cameOnline: cameOnline,
                becameUnmetered: becameUnmetered,
                becameMetered: becameMetered
            )
            for cont in transitionListeners {
                cont.yield(transition)
            }
        }
        if shouldEmitUnmetered {
            for cont in unmeteredListeners {
                cont.yield(isUnmeteredNow)
            }
        }
    }

    private func handleUnsatisfiedPath(
        requiresConnection: Bool,
        metered: Bool,
        signature: String
    ) {
        lock.lock()
        let hadInitial = _hasReceivedInitialPath
        if !hadInitial {
            _hasReceivedInitialPath = true
            _isInHandoff = false
            let snap = NetworkSnapshot(
                isConnected: false,
                requiresConnection: requiresConnection,
                isMetered: metered,
                isVpn: false,
                interfaceKind: .none,
                interfaceSignature: signature,
                generation: _snapshot.generation
            )
            _snapshot = snap
            let pathWaiters = Array(initialPathWaiters.values)
            initialPathWaiters.removeAll()
            lock.unlock()
            for waiter in pathWaiters {
                waiter.resume(returning: snap)
            }
            return
        }

        if !_snapshot.isConnected {
            _isInHandoff = false
            _snapshot = NetworkSnapshot(
                isConnected: false,
                requiresConnection: requiresConnection,
                isMetered: metered,
                isVpn: false,
                interfaceKind: .none,
                interfaceSignature: signature,
                generation: _snapshot.generation
            )
            lock.unlock()
            return
        }

        // Currently online: immediately enter handoff grace window so mirrors aren't poisoned,
        // and debounce committing offline state so brief Wi-Fi <-> Cellular / VPN switches stay seamless.
        _isInHandoff = true
        _offlineDebounceToken &+= 1
        let token = _offlineDebounceToken
        _offlineDebounceTask?.cancel()

        if offlineDebounceSeconds <= 0 {
            _offlineDebounceTask = nil
            lock.unlock()
            commitOfflineState(requiresConnection: requiresConnection, metered: metered, signature: signature, expectedToken: token)
            return
        }

        let delayNs = UInt64(max(1, (offlineDebounceSeconds * 1_000_000_000.0).rounded()))
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.commitOfflineState(
                requiresConnection: requiresConnection,
                metered: metered,
                signature: signature,
                expectedToken: token
            )
        }
        _offlineDebounceTask = task
        lock.unlock()
    }

    private func commitOfflineState(
        requiresConnection: Bool,
        metered: Bool,
        signature: String,
        expectedToken: UInt64
    ) {
        lock.lock()
        guard _offlineDebounceToken == expectedToken, _isInHandoff else {
            lock.unlock()
            return
        }
        _offlineDebounceTask = nil
        _isInHandoff = false
        let prev = _snapshot
        let wasUnmetered = prev.isConnected && !prev.isMetered
        let newSnap = NetworkSnapshot(
            isConnected: false,
            requiresConnection: requiresConnection,
            isMetered: metered,
            isVpn: false,
            interfaceKind: .none,
            interfaceSignature: signature,
            generation: prev.generation &+ 1
        )
        _snapshot = newSnap
        let transitionListeners = Array(transitionContinuations.values)
        let unmeteredListeners = wasUnmetered ? Array(unmeteredContinuations.values) : []
        lock.unlock()

        let transition = NetworkTransition(
            snapshot: newSnap,
            routeChanged: true,
            cameOnline: false,
            becameUnmetered: false,
            becameMetered: false
        )
        for cont in transitionListeners {
            cont.yield(transition)
        }
        for cont in unmeteredListeners {
            cont.yield(false)
        }
    }

    public static func resolveEffectiveMode(configured: PreloadMode, metered: Bool) -> PreloadMode {
        metered ? .dataSaver : configured
    }

    public func observeNetworkTransitions() -> AsyncStream<NetworkTransition> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            lock.lock()
            transitionContinuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.transitionContinuations.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    public func observeUnmeteredTransitions() -> AsyncStream<Bool> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.lock()
            unmeteredContinuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.unmeteredContinuations.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    private func currentInitialPathState() -> (ready: Bool, snapshot: NetworkSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        return (_hasReceivedInitialPath || monitor == nil, _snapshot)
    }

    /// Waits for the initial `NWPathMonitor` snapshot before startup preloading evaluates network state.
    @discardableResult
    public func awaitInitialPath(timeoutSeconds: Double = 2.0) async -> NetworkSnapshot {
        let initial = currentInitialPathState()
        if initial.ready {
            return initial.snapshot
        }

        guard timeoutSeconds > 0, !Task.isCancelled else {
            return initial.snapshot
        }

        let waiterId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<NetworkSnapshot, Never>) in
                if self.registerInitialPathWaiter(id: waiterId, continuation: continuation) {
                    let timeoutNs = UInt64(max(1, (timeoutSeconds * 1_000_000_000.0).rounded()))
                    Task.detached(priority: .utility) { [weak self] in
                        try? await Task.sleep(nanoseconds: timeoutNs)
                        self?.resolveInitialPathWaiter(id: waiterId)
                    }
                }
            }
        } onCancel: {
            self.resolveInitialPathWaiter(id: waiterId)
        }
    }

    private func registerInitialPathWaiter(
        id: UUID,
        continuation: CheckedContinuation<NetworkSnapshot, Never>
    ) -> Bool {
        lock.lock()
        if _hasReceivedInitialPath || monitor == nil {
            let snap = _snapshot
            lock.unlock()
            continuation.resume(returning: snap)
            return false
        }
        if Task.isCancelled {
            let snap = _snapshot
            lock.unlock()
            continuation.resume(returning: snap)
            return false
        }
        initialPathWaiters[id] = continuation
        lock.unlock()
        return true
    }

    private func resolveInitialPathWaiter(id: UUID) {
        lock.lock()
        let waiter = initialPathWaiters.removeValue(forKey: id)
        let snap = _snapshot
        lock.unlock()
        waiter?.resume(returning: snap)
    }

    public func awaitConnected(timeoutSeconds: Double) async -> Bool {
        if !isInHandoffOrOffline {
            return true
        }
        guard timeoutSeconds > 0, !Task.isCancelled else { return false }

        let waiterId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if self.registerConnectedWaiter(id: waiterId, continuation: continuation) {
                    let timeoutNs = UInt64(max(1, (timeoutSeconds * 1_000_000_000.0).rounded()))
                    Task.detached(priority: .utility) { [weak self] in
                        try? await Task.sleep(nanoseconds: timeoutNs)
                        self?.resolveConnectedWaiter(id: waiterId, connected: false)
                    }
                }
            }
        } onCancel: {
            self.resolveConnectedWaiter(id: waiterId, connected: false)
        }
    }

    private func registerConnectedWaiter(id: UUID, continuation: CheckedContinuation<Bool, Never>) -> Bool {
        lock.lock()
        if _snapshot.isConnected && !_isInHandoff {
            lock.unlock()
            continuation.resume(returning: true)
            return false
        }
        if Task.isCancelled {
            lock.unlock()
            continuation.resume(returning: false)
            return false
        }
        connectedWaiters[id] = continuation
        lock.unlock()
        return true
    }

    private func resolveConnectedWaiter(id: UUID, connected: Bool) {
        lock.lock()
        let waiter = connectedWaiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(returning: connected)
    }

    public var snapshot: NetworkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot
    }

    public var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot.generation
    }

    public var isMetered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot.isMetered
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot.isConnected
    }

    public var isVpn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot.isVpn
    }

    public var isInHandoffOrOffline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !_snapshot.isConnected || _isInHandoff
    }

    public var onlineRecoveryTick: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _onlineRecoveryTick
    }

    public var allowLargeCellularBuffer: Bool {
        allowLargeCellularBufferProvider()
    }

    public var effectiveMode: PreloadMode {
        Self.resolveEffectiveMode(
            configured: preloadModeProvider(),
            metered: isMetered && !allowLargeCellularBuffer
        )
    }

    public var allowBackgroundVideoPreload: Bool {
        effectiveMode != .dataSaver && (!isMetered || allowLargeCellularBuffer)
    }

    public var allowWatchNextVideoPreload: Bool {
        preloadModeProvider() != .dataSaver && (!isMetered || allowLargeCellularBuffer)
    }

    public var allowBackgroundCatalogPreload: Bool {
        effectiveMode != .dataSaver
    }

    /// Active playback sliding disk lookahead window:
    /// 512 MB on unmetered Wi-Fi/Ethernet/VPN-over-Wi-Fi (or cellular override), 64 MB on metered cellular.
    public var activeStreamingAheadWindowBytes: Int64 {
        (!isMetered || allowLargeCellularBuffer) ? 512 * 1024 * 1024 : 64 * 1024 * 1024
    }

    /// Active playback Tier-A pinned lookahead window:
    /// 128 MB unmetered/override, 32 MB metered cellular.
    public var activeStreamingPinAheadBytes: Int64 {
        (!isMetered || allowLargeCellularBuffer) ? 128 * 1024 * 1024 : 32 * 1024 * 1024
    }

    /// Active playback parallel chunk worker concurrency: 4 unmetered/override, 2 cellular.
    public var activeStreamingConcurrency: Int {
        (!isMetered || allowLargeCellularBuffer) ? 4 : 2
    }

    public var maxContinueWatchingCount: Int {
        switch effectiveMode {
        case .aggressive: return 15
        case .balanced: return 5
        case .dataSaver: return 0
        }
    }

    public func continueVideoBytes(index: Int) -> Int64 {
        guard !isMetered || allowLargeCellularBuffer else { return 0 }
        switch effectiveMode {
        case .aggressive:
            if index == 0 { return 8 * 1024 * 1024 }
            if index <= 2 { return 6 * 1024 * 1024 }
            if index < 15 { return 5 * 1024 * 1024 }
            return 0
        case .balanced:
            if index == 0 { return 4 * 1024 * 1024 }
            if index <= 2 { return 3 * 1024 * 1024 }
            return 0
        case .dataSaver:
            return 0
        }
    }

    public var continueWatchingVideoBytes: Int64 {
        continueVideoBytes(index: 0)
    }

    public var bannerVideoCount: Int {
        switch effectiveMode {
        case .aggressive: return 5
        case .balanced: return 1
        case .dataSaver: return 0
        }
    }

    public func bannerVideoBytes(index: Int) -> Int64 {
        guard !isMetered || allowLargeCellularBuffer else { return 0 }
        switch effectiveMode {
        case .aggressive: return index == 0 ? 6 * 1024 * 1024 : 5 * 1024 * 1024
        case .balanced: return index == 0 ? 3 * 1024 * 1024 : 0
        case .dataSaver: return 0
        }
    }

    public var bookmarkDetailCount: Int {
        switch effectiveMode {
        case .aggressive: return 15
        case .balanced: return 3
        case .dataSaver: return 0
        }
    }

    public var bookmarkVideoCount: Int {
        effectiveMode == .aggressive && (!isMetered || allowLargeCellularBuffer) ? 15 : 0
    }

    public var bookmarkVideoBytes: Int64 {
        effectiveMode == .aggressive && (!isMetered || allowLargeCellularBuffer) ? 4608 * 1024 : 0
    }

    public var homePopularDetailCount: Int {
        switch effectiveMode {
        case .aggressive: return 12
        case .balanced: return 4
        case .dataSaver: return 0
        }
    }

    public var homeScheduleDetailCount: Int {
        switch effectiveMode {
        case .aggressive: return 24
        case .balanced: return 4
        case .dataSaver: return 0
        }
    }

    public var homeShowVideoBytes: Int64 {
        effectiveMode == .aggressive && (!isMetered || allowLargeCellularBuffer) ? 4 * 1024 * 1024 : 0
    }

    public var catalogDetailCount: Int {
        switch effectiveMode {
        case .aggressive: return 10
        case .balanced: return 3
        case .dataSaver: return 0
        }
    }

    public var catalogVideoCount: Int {
        effectiveMode == .aggressive && (!isMetered || allowLargeCellularBuffer) ? 8 : 0
    }

    public var detailPrimaryVideoBytes: Int64 {
        guard !isMetered || allowLargeCellularBuffer else { return 0 }
        switch effectiveMode {
        case .aggressive: return 8 * 1024 * 1024
        case .balanced: return 4 * 1024 * 1024
        case .dataSaver: return 0
        }
    }

    public var detailFollowupVideoBytes: Int64 {
        effectiveMode == .aggressive && (!isMetered || allowLargeCellularBuffer) ? 4 * 1024 * 1024 : 0
    }

    /// Cap for low-priority continuous rolling buffering of the top Continue Watching episode on app open.
    public var backgroundContinuousBufferBytes: Int64 {
        guard allowBackgroundVideoPreload else { return 0 }
        switch effectiveMode {
        case .aggressive: return 128 * 1024 * 1024
        case .balanced: return 32 * 1024 * 1024
        case .dataSaver: return 0
        }
    }

    /// Cap for low-priority continuous rolling buffering of the top Continue Watching item's Watch Next episode.
    public var backgroundWatchNextContinuousBufferBytes: Int64 {
        guard allowWatchNextVideoPreload else { return 0 }
        switch preloadModeProvider() {
        case .aggressive: return 64 * 1024 * 1024
        case .balanced: return 24 * 1024 * 1024
        case .dataSaver: return 0
        }
    }

    public var nextEpisodeInitialBytes: Int64 {
        guard allowWatchNextVideoPreload else { return 0 }
        switch preloadModeProvider() {
        case .aggressive: return 6 * 1024 * 1024
        case .balanced: return 4 * 1024 * 1024
        case .dataSaver: return 0
        }
    }

    public var nextEpisodeEscalatedBytes: Int64 {
        guard allowWatchNextVideoPreload else { return 0 }
        switch preloadModeProvider() {
        case .aggressive: return 64 * 1024 * 1024
        case .balanced: return 24 * 1024 * 1024
        case .dataSaver: return 0
        }
    }

    public var nextEpisodeVideoBytes: Int64 {
        nextEpisodeInitialBytes
    }
}
