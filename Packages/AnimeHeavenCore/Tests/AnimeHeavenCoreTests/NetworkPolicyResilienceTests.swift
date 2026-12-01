import Foundation
import Testing
@testable import AnimeHeavenCore

@Suite("NetworkPolicyResilience")
struct NetworkPolicyResilienceTests {

    @Test func interfaceSignatureAndVpnToggleBumpGenerationAndClassifyMetering() async {
        let policy = NetworkPolicy(
            preloadModeProvider: { .aggressive },
            allowLargeCellularBufferProvider: { false },
            startMonitor: false,
            offlineDebounceSeconds: 0.2
        )

        let stream = policy.observeNetworkTransitions()
        let collector = Task<[NetworkTransition], Never> {
            var collected: [NetworkTransition] = []
            for await transition in stream {
                collected.append(transition)
                if collected.count >= 3 { break }
            }
            return collected
        }
        try? await Task.sleep(for: .milliseconds(20))

        // 1. Baseline Wi-Fi (initial path establishes baseline without spurious transition)
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi)]
        )
        let gen0 = policy.currentGeneration
        #expect(policy.isConnected)
        #expect(!policy.isMetered)
        #expect(!policy.isVpn)
        #expect(policy.snapshot.interfaceKind == .wifi)

        // 2. VPN enabled over Wi-Fi -> bumps generation, routeChanged = true, stays unmetered
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: [
                RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi),
                RawNetworkInterface(name: "utun4", typeLabel: "other", kind: .vpn)
            ]
        )
        #expect(policy.currentGeneration == gen0 + 1)
        #expect(policy.isVpn)
        #expect(!policy.isMetered)
        #expect(policy.snapshot.interfaceKind == .vpn)

        // 3. Switch to VPN over Cellular -> bumps generation, becomes metered
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: true,
            isConstrained: false,
            interfaces: [
                RawNetworkInterface(name: "pdp_ip0", typeLabel: "cell", kind: .cellular),
                RawNetworkInterface(name: "utun4", typeLabel: "other", kind: .vpn)
            ]
        )
        #expect(policy.currentGeneration == gen0 + 2)
        #expect(policy.isVpn)
        #expect(policy.isMetered)

        // 4. Switch back to plain Wi-Fi -> bumps generation, becomes unmetered
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi)]
        )
        #expect(policy.currentGeneration == gen0 + 3)
        #expect(!policy.isVpn)
        #expect(!policy.isMetered)

        let events = await collector.value
        #expect(events.count == 3)
        #expect(events[0].routeChanged && events[0].snapshot.isVpn && !events[0].snapshot.isMetered)
        #expect(events[1].routeChanged && events[1].becameMetered)
        #expect(events[2].routeChanged && events[2].becameUnmetered)
    }

    @Test func vpnMeteringRespectsPathCostRatherThanAvailableAlternatives() {
        let policy = NetworkPolicy(preloadModeProvider: { .aggressive }, startMonitor: false)
        let interfaces = [
            RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi),
            RawNetworkInterface(name: "pdp_ip0", typeLabel: "cell", kind: .cellular),
            RawNetworkInterface(name: "utun4", typeLabel: "other", kind: .vpn)
        ]
        policy.applyPathUpdate(
            isSatisfied: true, requiresConnection: false, isExpensive: true,
            isConstrained: false, interfaces: interfaces
        )
        #expect(policy.isMetered)
        #expect(policy.activeStreamingAheadWindowBytes == 64 * 1024 * 1024)
        policy.applyPathUpdate(
            isSatisfied: true, requiresConnection: false, isExpensive: false,
            isConstrained: false, interfaces: interfaces
        )
        #expect(!policy.isMetered)
        #expect(policy.activeStreamingAheadWindowBytes == 512 * 1024 * 1024)
    }

    @Test func offlineDebounceSuppressesBriefFlapsAndCommitsRealOutage() async {
        let policy = NetworkPolicy(
            preloadModeProvider: { .aggressive },
            allowLargeCellularBufferProvider: { false },
            startMonitor: false,
            offlineDebounceSeconds: 0.25
        )

        // Baseline Wi-Fi
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi)]
        )

        let stream = policy.observeNetworkTransitions()
        let collected = Task<[NetworkTransition], Never> {
            var list: [NetworkTransition] = []
            for await event in stream {
                list.append(event)
                if list.count >= 3 { break }
            }
            return list
        }
        try? await Task.sleep(for: .milliseconds(20))

        // Brief flap (< 250ms): enters handoff immediately, does NOT emit offline
        policy.applyPathUpdate(
            isSatisfied: false,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: []
        )
        #expect(policy.isInHandoffOrOffline)
        #expect(policy.isConnected) // Still debounced!

        let waiter = Task { await policy.awaitConnected(timeoutSeconds: 2.0) }
        try? await Task.sleep(for: .milliseconds(60))

        // Recovers to Cellular within grace window -> NO offline transition emitted!
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: true,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "pdp_ip0", typeLabel: "cell", kind: .cellular)]
        )
        #expect(await waiter.value == true)
        #expect(!policy.isInHandoffOrOffline)
        #expect(policy.isConnected)

        // Sustained drop (> 250ms) -> commits offline, then recovers with cameOnline = true
        let tickBefore = policy.onlineRecoveryTick
        policy.applyPathUpdate(
            isSatisfied: false,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: []
        )
        for _ in 0..<40 where policy.isConnected {
            try? await Task.sleep(for: .milliseconds(30))
        }
        #expect(!policy.isConnected)
        #expect(policy.isInHandoffOrOffline)

        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi)]
        )
        #expect(policy.isConnected)
        #expect(policy.onlineRecoveryTick > tickBefore)

        let events = await collected.value
        #expect(events.count == 3)
        // Event 0: Cellular handoff recovery (never went offline!)
        #expect(events[0].snapshot.isConnected && events[0].routeChanged && !events[0].cameOnline && events[0].becameMetered)
        // Event 1: Committed offline after debounce
        #expect(!events[1].snapshot.isConnected && events[1].routeChanged)
        // Event 2: Came back online
        #expect(events[2].snapshot.isConnected && events[2].cameOnline && events[2].becameUnmetered)
    }

    @Test func streamingLookaheadWindowRespectsCellularAndOverrideToggle() {
        final class ToggleBox: @unchecked Sendable { var allow = false }
        let box = ToggleBox()
        let policy = NetworkPolicy(
            preloadModeProvider: { .aggressive },
            allowLargeCellularBufferProvider: { box.allow },
            startMonitor: false
        )

        // Unmetered Wi-Fi -> 512 MB lookahead, 128 MB pin, 4 workers, 64 MB Watch Next
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: false,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "en0", typeLabel: "wifi", kind: .wifi)]
        )
        #expect(policy.activeStreamingAheadWindowBytes == 512 * 1024 * 1024)
        #expect(policy.activeStreamingPinAheadBytes == 128 * 1024 * 1024)
        #expect(policy.activeStreamingConcurrency == 4)
        #expect(policy.nextEpisodeEscalatedBytes == 64 * 1024 * 1024)

        // Metered Cellular (toggle OFF) -> 64 MB lookahead, 32 MB pin, 2 workers, 0 Watch Next
        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: true,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "pdp_ip0", typeLabel: "cell", kind: .cellular)]
        )
        #expect(policy.activeStreamingAheadWindowBytes == 64 * 1024 * 1024)
        #expect(policy.activeStreamingPinAheadBytes == 32 * 1024 * 1024)
        #expect(policy.activeStreamingConcurrency == 2)
        #expect(policy.nextEpisodeEscalatedBytes == 0)

        // Metered Cellular (toggle ON) -> full 512 MB lookahead, 128 MB pin, 4 workers, 64 MB Watch Next
        box.allow = true
        #expect(policy.activeStreamingAheadWindowBytes == 512 * 1024 * 1024)
        #expect(policy.activeStreamingPinAheadBytes == 128 * 1024 * 1024)
        #expect(policy.activeStreamingConcurrency == 4)
        #expect(policy.nextEpisodeEscalatedBytes == 64 * 1024 * 1024)
    }

    @Test @MainActor func settingsStorePersistsCacheLimitAndCellularBufferToggle() {
        let suite = "net.resilience.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        #expect(store.videoCacheLimit == .auto)
        #expect(store.allowLargeCellularBuffer == false)
        #expect(store.currentVideoCacheLimitNonisolated() == .auto)
        #expect(store.currentAllowLargeCellularBufferNonisolated() == false)

        store.videoCacheLimit = .gb8
        store.allowLargeCellularBuffer = true
        #expect(store.currentVideoCacheLimitNonisolated() == .gb8)
        #expect(store.currentAllowLargeCellularBufferNonisolated() == true)

        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.videoCacheLimit == .gb8)
        #expect(reloaded.allowLargeCellularBuffer == true)
    }

    @Test func animeHeavenClientClassifiesTransientErrorsAccurately() {
        #expect(AnimeHeavenClient.isTransientError(URLError(.networkConnectionLost)))
        #expect(AnimeHeavenClient.isTransientError(URLError(.notConnectedToInternet)))
        #expect(AnimeHeavenClient.isTransientError(URLError(.timedOut)))
        #expect(AnimeHeavenClient.isTransientError(URLError(.dnsLookupFailed)))
        #expect(AnimeHeavenClient.isTransientError(AnimeHeavenClientError.httpError(statusCode: 503, url: "https://animeheaven.me")))
        #expect(AnimeHeavenClient.isTransientError(AnimeHeavenClientError.httpError(statusCode: 429, url: "https://animeheaven.me")))
        #expect(!AnimeHeavenClient.isTransientError(AnimeHeavenClientError.httpError(statusCode: 404, url: "https://animeheaven.me")))
        #expect(!AnimeHeavenClient.isTransientError(AnimeHeavenClientError.invalidURL("bad")))
    }

    @Test func allowLargeCellularBufferEnablesStartupBufferingBudgetsAndAwaitInitialPath() async {
        final class ToggleBox: @unchecked Sendable { var allow = false }
        let box = ToggleBox()
        let policy = NetworkPolicy(
            preloadModeProvider: { .aggressive },
            allowLargeCellularBufferProvider: { box.allow },
            startMonitor: false
        )
        let initial = await policy.awaitInitialPath(timeoutSeconds: 0.2)
        #expect(initial.isConnected)

        policy.applyPathUpdate(
            isSatisfied: true,
            requiresConnection: false,
            isExpensive: true,
            isConstrained: false,
            interfaces: [RawNetworkInterface(name: "pdp_ip0", typeLabel: "cell", kind: .cellular)]
        )
        #expect(!policy.allowBackgroundVideoPreload)
        #expect(policy.continueVideoBytes(index: 0) == 0)
        #expect(policy.bannerVideoBytes(index: 0) == 0)
        #expect(policy.bookmarkVideoBytes == 0)
        #expect(policy.homeShowVideoBytes == 0)

        box.allow = true
        #expect(policy.allowBackgroundVideoPreload)
        #expect(policy.continueVideoBytes(index: 0) == 8 * 1024 * 1024)
        #expect(policy.bannerVideoBytes(index: 0) == 6 * 1024 * 1024)
        #expect(policy.bookmarkVideoBytes == 4608 * 1024)
        #expect(policy.homeShowVideoBytes == 4 * 1024 * 1024)
        #expect(policy.backgroundContinuousBufferBytes == 128 * 1024 * 1024)
    }
}
